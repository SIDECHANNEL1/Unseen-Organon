import AppKit
import CoreGraphics
import Foundation
import SkydiveCore

/// Pure global top-left Quartz geometry, target IoU padding clamping, WCAG 2.1 sRGB contrast,
/// and pairwise-disjoint 24x24 pt dismiss-badge placement for all 5 Milestone 2 overlay shapes.
///
/// INVARIANT: Every input and output coordinate is in global top-left Quartz points (`+X` right, `+Y` down).
/// Never queries the active-key-window screen API.
public enum AnnotationGeometry {
    /// Minimum target-highlight IoU required by `M2_PLAN.md` §1.1 #5 & §5.2 (`>= 0.65`, comfortably above `>= 0.50` M9 gate).
    public static let minimumTargetHighlightIoU: Double = 0.65

    /// Internal quadratic target with safety margin so floating-point rounding never dips below `0.65`.
    private static let calculationTargetHighlightIoU: Double = 0.665

    public static let preferredHighlightPaddingPt: CGFloat = 6.0
    public static let maxArrowTipOffsetFromAnchorEdgePt: CGFloat = 2.0
    public static let defaultArrowShaftLengthPt: CGFloat = 52.0
    public static let dismissBadgeSizePt: CGSize = ResolvedAnnotationItem.dismissBadgeSizePt
    public static let minimumDismissBadgeClearancePt: CGFloat = 2.0

    private static let defaultFallbackAnchorSizePt = CGSize(width: 140, height: 36)
    private static let swatchCardDefaultSizePt = CGSize(width: 216, height: 68)

    // MARK: - Display Discovery (Zero Active-Key-Window Screen Queries)

    public static func fallbackPrimaryDisplayDescriptor() -> DisplayGeometryDescriptor {
        let mainID = CGMainDisplayID()
        let rawBounds = CGDisplayBounds(mainID)
        let quartzBounds: CGRect
        if isPositiveFiniteRect(rawBounds) {
            quartzBounds = rawBounds
        } else {
            quartzBounds = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        }
        let primaryHeight = quartzBounds.height
        let pxW = max(Int(quartzBounds.width), CGDisplayPixelsWide(mainID))
        let pxH = max(Int(quartzBounds.height), CGDisplayPixelsHigh(mainID))
        let scale = quartzBounds.width > 0 ? (Double(pxW) / Double(quartzBounds.width)) : 1.0
        let appKitFrame = QuartzScreenGeometry.appKitRect(
            fromQuartz: quartzBounds,
            primaryScreenHeightPt: primaryHeight
        )
        return DisplayGeometryDescriptor(
            displayID: mainID == 0 ? 1 : mainID,
            appKitFramePt: appKitFrame,
            quartzFramePt: quartzBounds,
            backingScaleFactor: scale > 0 ? scale : 1.0,
            pixelWidth: pxW,
            pixelHeight: pxH
        )
    }

    @MainActor
    public static func liveDisplayDescriptors(from screens: [NSScreen] = NSScreen.screens) -> [DisplayGeometryDescriptor] {
        guard !screens.isEmpty else {
            return liveDisplayDescriptorsFromCoreGraphics()
        }
        let primaryHeight = screens.first?.frame.height ?? QuartzScreenGeometry.mainDisplayHeightPt()
        let screenNumberKey = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")

        var descriptors: [DisplayGeometryDescriptor] = []
        descriptors.reserveCapacity(screens.count)

        for (index, screen) in screens.enumerated() {
            let displayID = (screen.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value
                ?? UInt32(index + 1)
            let scale = Double(screen.backingScaleFactor) > 0 ? Double(screen.backingScaleFactor) : 1.0
            let appKitFrame = screen.frame
            let quartzFrame = QuartzScreenGeometry.quartzRect(
                fromAppKit: appKitFrame,
                primaryScreenHeightPt: primaryHeight
            )
            let pxW = max(0, Int((Double(appKitFrame.width) * scale).rounded()))
            let pxH = max(0, Int((Double(appKitFrame.height) * scale).rounded()))
            descriptors.append(
                DisplayGeometryDescriptor(
                    displayID: displayID,
                    appKitFramePt: appKitFrame,
                    quartzFramePt: quartzFrame,
                    backingScaleFactor: scale,
                    pixelWidth: pxW,
                    pixelHeight: pxH
                )
            )
        }

        return descriptors.isEmpty ? [fallbackPrimaryDisplayDescriptor()] : descriptors
    }

    public static func liveDisplayDescriptorsFromCoreGraphics() -> [DisplayGeometryDescriptor] {
        let mainID = CGMainDisplayID()
        let primaryHeight = CGDisplayBounds(mainID).height
        guard primaryHeight > 0 else {
            return [fallbackPrimaryDisplayDescriptor()]
        }

        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return [fallbackPrimaryDisplayDescriptor()]
        }

        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &activeIDs, &displayCount) == .success else {
            return [fallbackPrimaryDisplayDescriptor()]
        }

        var descriptors: [DisplayGeometryDescriptor] = []
        descriptors.reserveCapacity(Int(displayCount))

        for index in 0..<Int(displayCount) {
            let id = activeIDs[index]
            let quartzBounds = CGDisplayBounds(id)
            guard isPositiveFiniteRect(quartzBounds) else {
                continue
            }
            let pxW: Int
            let pxH: Int
            let scale: Double
            if let mode = CGDisplayCopyDisplayMode(id) {
                pxW = mode.pixelWidth
                pxH = mode.pixelHeight
                scale = quartzBounds.width > 0 ? (Double(pxW) / Double(quartzBounds.width)) : 1.0
            } else {
                pxW = CGDisplayPixelsWide(id)
                pxH = CGDisplayPixelsHigh(id)
                scale = quartzBounds.width > 0 ? (Double(pxW) / Double(quartzBounds.width)) : 1.0
            }
            let appKitFrame = QuartzScreenGeometry.appKitRect(
                fromQuartz: quartzBounds,
                primaryScreenHeightPt: primaryHeight
            )
            descriptors.append(
                DisplayGeometryDescriptor(
                    displayID: id,
                    appKitFramePt: appKitFrame,
                    quartzFramePt: quartzBounds,
                    backingScaleFactor: scale > 0 ? scale : 1.0,
                    pixelWidth: max(0, pxW),
                    pixelHeight: max(0, pxH)
                )
            )
        }

        return descriptors.isEmpty ? [fallbackPrimaryDisplayDescriptor()] : descriptors
    }

    public static func selectDisplay(
        for rectQuartzPt: CGRect,
        in displays: [DisplayGeometryDescriptor]
    ) -> DisplayGeometryDescriptor {
        let validDisplays = displays.filter { isPositiveFiniteRect($0.quartzFramePt) }
        guard let firstValid = validDisplays.first else {
            return fallbackPrimaryDisplayDescriptor()
        }

        var bestDisplay: DisplayGeometryDescriptor?
        var bestArea: CGFloat = 0

        if isPositiveFiniteRect(rectQuartzPt) {
            for candidate in validDisplays {
                let inter = candidate.quartzFramePt.intersection(rectQuartzPt)
                if !inter.isNull, inter.width > 0, inter.height > 0 {
                    let area = inter.width * inter.height
                    if area > bestArea {
                        bestArea = area
                        bestDisplay = candidate
                    }
                }
            }
            if let bestDisplay {
                return bestDisplay
            }
        }

        let probePoint = CGPoint(x: rectQuartzPt.midX, y: rectQuartzPt.midY)
        if probePoint.x.isFinite, probePoint.y.isFinite {
            if let containing = validDisplays.first(where: { $0.quartzFramePt.contains(probePoint) }) {
                return containing
            }
            return validDisplays.min { lhs, rhs in
                squaredDistance(from: probePoint, to: CGPoint(x: lhs.quartzFramePt.midX, y: lhs.quartzFramePt.midY))
                    < squaredDistance(from: probePoint, to: CGPoint(x: rhs.quartzFramePt.midX, y: rhs.quartzFramePt.midY))
            } ?? firstValid
        }

        return firstValid
    }

    // MARK: - Hex Parsing & WCAG 2.1 Contrast Math

    public static func parseHexColor(_ rawHex: String?) -> SkydiveColorToken? {
        guard let rawHex else {
            return nil
        }
        var trimmed = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            trimmed.removeFirst()
        } else if trimmed.lowercased().hasPrefix("0x") {
            trimmed.removeFirst(2)
        }

        let expanded: String
        switch trimmed.count {
        case 3:
            let chars = Array(trimmed)
            expanded = String([chars[0], chars[0], chars[1], chars[1], chars[2], chars[2]])
        case 6:
            expanded = trimmed
        case 8:
            expanded = String(trimmed.prefix(6))
        default:
            return nil
        }

        guard expanded.unicodeScalars.allSatisfy({ scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x46)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
        }),
        let rgbValue = UInt32(expanded, radix: 16) else {
            return nil
        }

        let red = UInt8((rgbValue >> 16) & 0xFF)
        let green = UInt8((rgbValue >> 8) & 0xFF)
        let blue = UInt8(rgbValue & 0xFF)
        return SkydiveColorToken(redByte: red, greenByte: green, blueByte: blue, alpha: 1.0)
    }

    public static func wcagContrastRatio(
        between first: SkydiveColorToken,
        and second: SkydiveColorToken
    ) -> Double {
        first.contrastRatio(against: second)
    }

    public static func wcagContrastRatio(
        foregroundHex: String,
        backgroundHex: String
    ) -> Double? {
        guard let fg = parseHexColor(foregroundHex),
              let bg = parseHexColor(backgroundHex) else {
            return nil
        }
        return wcagContrastRatio(between: fg, and: bg)
    }

    public static func formattedContrastRatio(
        between first: SkydiveColorToken,
        and second: SkydiveColorToken
    ) -> String {
        String(format: "%.1f:1", wcagContrastRatio(between: first, and: second))
    }

    // MARK: - Target Highlight Padding Clamp (IoU >= 0.65 Invariant)

    /// Solves `(W + 2p)(H + 2p) <= (W * H) / minimumIoU` for uniform padding `p >= 0`.
    public static func maximumUniformPadding(
        width: CGFloat,
        height: CGFloat,
        minimumIoU: Double = minimumTargetHighlightIoU
    ) -> CGFloat {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            return 0
        }
        let clampedTargetIoU = min(0.9999, max(0.01, minimumIoU))
        let w = Double(width)
        let h = Double(height)
        let b = w + h
        let c = (w * h) * ((1.0 / clampedTargetIoU) - 1.0)
        let discriminant = max(0.0, (b * b) + (4.0 * c))
        let maxPadding = (discriminant.squareRoot() - b) / 4.0
        return CGFloat(max(0.0, maxPadding))
    }

    /// Computes a display-clamped highlight rect around `anchorRectQuartzPt` guaranteeing
    /// `highlight.intersectionOverUnion(with: clampedAnchor) >= minimumIoU` (`0.65`).
    public static func clampedHighlightRect(
        for anchorRectQuartzPt: CGRect,
        within displayBoundsQuartzPt: CGRect,
        preferredPaddingPt: CGFloat = preferredHighlightPaddingPt,
        minimumIoU: Double = minimumTargetHighlightIoU
    ) -> CGRect {
        let clampedAnchor = clampPositiveRect(
            anchorRectQuartzPt,
            within: displayBoundsQuartzPt,
            minSize: CGSize(width: 2, height: 2)
        )
        let targetIoU = max(minimumIoU, calculationTargetHighlightIoU)
        let maxAllowedPad = maximumUniformPadding(
            width: clampedAnchor.width,
            height: clampedAnchor.height,
            minimumIoU: targetIoU
        )
        let appliedPad = min(max(0, preferredPaddingPt), maxAllowedPad)
        let padded = clampedAnchor.insetBy(dx: -appliedPad, dy: -appliedPad)
        let clampedHighlight = clampPositiveRect(
            padded,
            within: displayBoundsQuartzPt,
            minSize: clampedAnchor.size
        )

        if clampedHighlight.intersectionOverUnion(with: clampedAnchor) >= minimumIoU {
            return clampedHighlight
        }
        return clampedAnchor
    }

    // MARK: - Batch Resolution for All 5 Shapes

    public static func resolve(
        annotations: [AnnotationSpec],
        against snapshot: ObservationSnapshot,
        displays: [DisplayGeometryDescriptor],
        theme: SkydiveTheme = .dark
    ) -> [ResolvedAnnotationItem] {
        guard !annotations.isEmpty else {
            return []
        }

        let activeDisplays = displays.filter { isPositiveFiniteRect($0.quartzFramePt) }
        let resolvedDisplays = activeDisplays.isEmpty ? [fallbackPrimaryDisplayDescriptor()] : activeDisplays

        var items: [ResolvedAnnotationItem] = []
        items.reserveCapacity(annotations.count)

        var occupiedDismissRects: [CGRect] = []
        occupiedDismissRects.reserveCapacity(annotations.count)

        var occupiedCardRects: [CGRect] = []
        occupiedCardRects.reserveCapacity(annotations.count)

        for (zeroIndex, spec) in annotations.enumerated() {
            let badgeNumber = zeroIndex + 1
            let rawAnchor = resolveRawAnchorRect(
                for: spec,
                index: zeroIndex,
                against: snapshot,
                displays: resolvedDisplays
            )
            let display = selectDisplay(for: rawAnchor, in: resolvedDisplays)
            let displayBounds = display.quartzFramePt

            let anchorRect = clampPositiveRect(
                rawAnchor,
                within: displayBounds,
                minSize: CGSize(
                    width: min(4, displayBounds.width),
                    height: min(4, displayBounds.height)
                )
            )
            let highlightRect = clampedHighlightRect(
                for: anchorRect,
                within: displayBounds,
                preferredPaddingPt: preferredHighlightPaddingPt,
                minimumIoU: minimumTargetHighlightIoU
            )

            // Foreground & background hex + WCAG contrast resolution
            let defaultForeground = defaultAccentToken(for: spec.shape, theme: theme)
            let fgToken = parseHexColor(spec.colorHex) ?? defaultForeground
            let parsedBgToken = parseHexColor(spec.backgroundHex)
            let effectiveBgToken: SkydiveColorToken?
            if let parsedBgToken {
                effectiveBgToken = parsedBgToken
            } else if spec.shape == .colorSwatch {
                effectiveBgToken = theme.surfaceElevated
            } else {
                effectiveBgToken = nil
            }

            let resolvedForegroundHex = fgToken.hex
            let resolvedBackgroundHex = effectiveBgToken?.hex
            let contrastRatioText = effectiveBgToken.map { bg in
                formattedContrastRatio(between: fgToken, and: bg)
            }

            let trimmedText = spec.text?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyText = (trimmedText?.isEmpty == false) ? trimmedText : nil

            var arrowTail: CGPoint?
            var arrowTip: CGPoint?
            var arrowWingA: CGPoint?
            var arrowWingB: CGPoint?
            var calloutRect: CGRect?
            var swatchRect: CGRect?

            switch spec.shape {
            case .circle, .box:
                if let labelText = nonEmptyText {
                    let card = placeAdjacentCard(
                        desiredSize: estimateCalloutCardSize(for: labelText, within: displayBounds),
                        around: highlightRect,
                        within: displayBounds,
                        avoiding: occupiedCardRects
                    )
                    calloutRect = card
                    occupiedCardRects.append(card)
                }

            case .label:
                let effectiveLabelText = nonEmptyText
                    ?? candidateTitleFallback(for: spec, in: snapshot)
                    ?? "#\(badgeNumber)"
                let card = placeAdjacentCard(
                    desiredSize: estimateCalloutCardSize(for: effectiveLabelText, within: displayBounds),
                    around: highlightRect,
                    within: displayBounds,
                    avoiding: occupiedCardRects
                )
                calloutRect = card
                occupiedCardRects.append(card)

            case .arrow:
                let optionalCardSize = nonEmptyText.map {
                    estimateCalloutCardSize(for: $0, within: displayBounds)
                }
                let arrowGeo = resolveArrowAndOptionalCallout(
                    anchorRect: anchorRect,
                    highlightRect: highlightRect,
                    optionalCalloutSize: optionalCardSize,
                    within: displayBounds,
                    avoiding: occupiedCardRects
                )
                arrowTail = arrowGeo.tail
                arrowTip = arrowGeo.tip
                arrowWingA = arrowGeo.wingA
                arrowWingB = arrowGeo.wingB
                if let card = arrowGeo.calloutRect {
                    calloutRect = card
                    occupiedCardRects.append(card)
                }

            case .colorSwatch:
                let desiredSwatchSize = resolveSwatchCardDesiredSize(
                    extraText: nonEmptyText,
                    within: displayBounds
                )
                let card = placeAdjacentCard(
                    desiredSize: desiredSwatchSize,
                    around: highlightRect,
                    within: displayBounds,
                    avoiding: occupiedCardRects
                )
                swatchRect = card
                occupiedCardRects.append(card)
            }

            let dismissAnchorRect: CGRect
            switch spec.shape {
            case .colorSwatch:
                dismissAnchorRect = swatchRect ?? highlightRect
            case .label:
                dismissAnchorRect = calloutRect ?? highlightRect
            case .circle, .box, .arrow:
                dismissAnchorRect = highlightRect
            }

            var contentEnvelope = highlightRect
            if let calloutRect {
                contentEnvelope = contentEnvelope.union(calloutRect)
            }
            if let swatchRect {
                contentEnvelope = contentEnvelope.union(swatchRect)
            }
            if let arrowTail, let arrowTip {
                let arrowBounds = boundingRectOfArrow(
                    tail: arrowTail,
                    tip: arrowTip,
                    wingA: arrowWingA,
                    wingB: arrowWingB,
                    within: displayBounds
                )
                contentEnvelope = contentEnvelope.union(arrowBounds)
            }

            let dismissRect = resolveDisjointDismissRect(
                preferredAnchorRect: dismissAnchorRect,
                contentEnvelope: contentEnvelope,
                within: displayBounds,
                occupiedDismissRects: occupiedDismissRects
            )
            occupiedDismissRects.append(dismissRect)

            let fullEnvelope = clampPositiveRect(
                contentEnvelope.union(dismissRect),
                within: displayBounds,
                minSize: CGSize(
                    width: min(dismissBadgeSizePt.width, displayBounds.width),
                    height: min(dismissBadgeSizePt.height, displayBounds.height)
                )
            )

            let resolvedID = spec.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "annotation-\(badgeNumber)"
                : spec.id

            items.append(
                ResolvedAnnotationItem(
                    id: resolvedID,
                    badgeNumber: badgeNumber,
                    spec: spec,
                    displayID: display.displayID,
                    anchorRectQuartzPt: anchorRect,
                    highlightRectQuartzPt: highlightRect,
                    visualEnvelopeQuartzPt: fullEnvelope,
                    dismissRectQuartzPt: dismissRect,
                    arrowTailQuartzPt: arrowTail,
                    arrowTipQuartzPt: arrowTip,
                    arrowWingAQuartzPt: arrowWingA,
                    arrowWingBQuartzPt: arrowWingB,
                    calloutCardRectQuartzPt: calloutRect,
                    swatchCardRectQuartzPt: swatchRect,
                    resolvedForegroundHex: resolvedForegroundHex,
                    resolvedBackgroundHex: resolvedBackgroundHex,
                    contrastRatioText: contrastRatioText
                )
            )
        }

        return items
    }

    // MARK: - Anchor & Candidate Resolution Helpers

    private static func defaultAccentToken(for shape: AnnotationSpec.Shape, theme: SkydiveTheme) -> SkydiveColorToken {
        switch shape {
        case .circle, .box, .colorSwatch:
            return theme.accentCyan
        case .arrow:
            return theme.accentAmber
        case .label:
            return theme.accentCyan
        }
    }

    private static func findMatchingCandidate(
        rawID: String,
        in snapshot: ObservationSnapshot
    ) -> CandidateElement? {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if let exact = snapshot.candidate(withID: trimmed) {
            return exact
        }
        if !trimmed.hasPrefix("#"), let prefixed = snapshot.candidate(withID: "#\(trimmed)") {
            return prefixed
        }
        return snapshot.candidates.first { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    private static func candidateTitleFallback(
        for spec: AnnotationSpec,
        in snapshot: ObservationSnapshot
    ) -> String? {
        guard let candidateID = spec.targetCandidateID,
              let candidate = findMatchingCandidate(rawID: candidateID, in: snapshot) else {
            return nil
        }
        if let title = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let desc = candidate.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return desc
        }
        return candidate.id
    }

    private static func resolveRawAnchorRect(
        for spec: AnnotationSpec,
        index: Int,
        against snapshot: ObservationSnapshot,
        displays: [DisplayGeometryDescriptor]
    ) -> CGRect {
        if let rawCandidateID = spec.targetCandidateID,
           let matched = findMatchingCandidate(rawID: rawCandidateID, in: snapshot),
           isPositiveFiniteRect(matched.screenRectPt) {
            return matched.screenRectPt
        }

        let referenceSpace: CGRect
        if let roiCrop = snapshot.roiCrop, isPositiveFiniteRect(roiCrop.boundsPt) {
            referenceSpace = roiCrop.boundsPt
        } else if let winBounds = snapshot.windowBoundsQuartzPt, isPositiveFiniteRect(winBounds) {
            referenceSpace = winBounds
        } else {
            referenceSpace = displays.first?.quartzFramePt ?? fallbackPrimaryDisplayDescriptor().quartzFramePt
        }

        if let norm = spec.normalizedRect,
           !norm.isNull, !norm.isInfinite,
           norm.origin.x.isFinite, norm.origin.y.isFinite,
           norm.size.width.isFinite, norm.size.height.isFinite {
            // Check if normalized [0, 1] space vs direct Quartz points (> 1.5 dimensions/origin)
            let looksNormalized = abs(norm.origin.x) <= 1.5
                && abs(norm.origin.y) <= 1.5
                && norm.size.width <= 1.5
                && norm.size.height <= 1.5
            if looksNormalized {
                let clampedNX = min(max(norm.origin.x, 0.0), 1.0)
                let clampedNY = min(max(norm.origin.y, 0.0), 1.0)
                let rawW = norm.size.width * referenceSpace.width
                let rawH = norm.size.height * referenceSpace.height
                let mappedW = rawW > 0 ? max(8.0, rawW) : 24.0
                let mappedH = rawH > 0 ? max(8.0, rawH) : 20.0
                let mapped = CGRect(
                    x: referenceSpace.minX + clampedNX * referenceSpace.width,
                    y: referenceSpace.minY + clampedNY * referenceSpace.height,
                    width: min(mappedW, max(1.0, referenceSpace.width - clampedNX * referenceSpace.width)),
                    height: min(mappedH, max(1.0, referenceSpace.height - clampedNY * referenceSpace.height))
                )
                return mapped
            } else if norm.size.width > 0, norm.size.height > 0 {
                return norm
            }
        }

        // Deterministic staggered fallback inside active window or primary display
        let staggerOffset = CGFloat(index % 6) * 44.0
        let width = min(defaultFallbackAnchorSizePt.width, referenceSpace.width)
        let height = min(defaultFallbackAnchorSizePt.height, referenceSpace.height)
        let x = referenceSpace.minX + min(max(24.0, (referenceSpace.width - width) * 0.5), max(0, referenceSpace.width - width))
        let y = referenceSpace.minY + min(max(32.0 + staggerOffset, 0), max(0, referenceSpace.height - height))
        return CGRect(x: x, y: y, width: max(4, width), height: max(4, height))
    }

    // MARK: - Arrow, Callout & Swatch Placement

    private enum ApproachSide: CaseIterable {
        case left
        case top
        case right
        case bottom
    }

    private struct ResolvedArrowResult {
        let tail: CGPoint
        let tip: CGPoint
        let wingA: CGPoint
        let wingB: CGPoint
        let calloutRect: CGRect?
    }

    private static func resolveArrowAndOptionalCallout(
        anchorRect: CGRect,
        highlightRect: CGRect,
        optionalCalloutSize: CGSize?,
        within displayBounds: CGRect,
        avoiding occupiedCards: [CGRect]
    ) -> ResolvedArrowResult {
        let margins: [(side: ApproachSide, room: CGFloat)] = [
            (.left, anchorRect.minX - displayBounds.minX),
            (.top, anchorRect.minY - displayBounds.minY),
            (.right, displayBounds.maxX - anchorRect.maxX),
            (.bottom, displayBounds.maxY - anchorRect.maxY)
        ]

        let bestSide = margins.max { lhs, rhs in lhs.room < rhs.room }?.side ?? .top
        let bestRoom = margins.first { $0.side == bestSide }?.room ?? 0

        // Tip must lie within <= 4.0 pt (we use <= 2.0 pt) of target anchorRect edge, clamped inside displayBounds.
        let tipGap = min(maxArrowTipOffsetFromAnchorEdgePt, max(0, bestRoom * 0.25))
        let rawTip: CGPoint
        let outwardUnit: CGPoint
        switch bestSide {
        case .left:
            rawTip = CGPoint(x: anchorRect.minX - tipGap, y: anchorRect.midY)
            outwardUnit = CGPoint(x: -1, y: 0)
        case .top:
            rawTip = CGPoint(x: anchorRect.midX, y: anchorRect.minY - tipGap)
            outwardUnit = CGPoint(x: 0, y: -1)
        case .right:
            rawTip = CGPoint(x: anchorRect.maxX + tipGap, y: anchorRect.midY)
            outwardUnit = CGPoint(x: 1, y: 0)
        case .bottom:
            rawTip = CGPoint(x: anchorRect.midX, y: anchorRect.maxY + tipGap)
            outwardUnit = CGPoint(x: 0, y: 1)
        }
        let tip = clampPoint(rawTip, within: displayBounds)

        let desiredShaft: CGFloat
        if let cardSize = optionalCalloutSize {
            let cardExtent = (bestSide == .left || bestSide == .right) ? cardSize.width : cardSize.height
            let usableForShaft = max(18.0, bestRoom - tipGap - cardExtent - 8.0)
            desiredShaft = min(defaultArrowShaftLengthPt, usableForShaft)
        } else {
            desiredShaft = min(defaultArrowShaftLengthPt, max(18.0, bestRoom - tipGap - 6.0))
        }

        var tail = clampPoint(
            CGPoint(
                x: tip.x + outwardUnit.x * desiredShaft,
                y: tip.y + outwardUnit.y * desiredShaft
            ),
            within: displayBounds.insetBy(
                dx: min(4.0, displayBounds.width * 0.25),
                dy: min(4.0, displayBounds.height * 0.25)
            )
        )

        // If anchor fills almost the entire display and clamped tail collapsed onto tip, offset tail cleanly inside displayBounds.
        if hypot(tail.x - tip.x, tail.y - tip.y) < 10.0 {
            let fallbackX = (tip.x - displayBounds.minX >= 28.0) ? (tip.x - 24.0) : min(displayBounds.maxX, tip.x + 24.0)
            let fallbackY = (tip.y - displayBounds.minY >= 28.0) ? (tip.y - 24.0) : min(displayBounds.maxY, tip.y + 24.0)
            tail = clampPoint(CGPoint(x: fallbackX, y: fallbackY), within: displayBounds)
        }

        var calloutRect: CGRect?
        if let cardSize = optionalCalloutSize {
            let candidateOrigin: CGPoint
            switch bestSide {
            case .left:
                candidateOrigin = CGPoint(x: tail.x - cardSize.width, y: tail.y - cardSize.height * 0.5)
            case .right:
                candidateOrigin = CGPoint(x: tail.x, y: tail.y - cardSize.height * 0.5)
            case .top:
                candidateOrigin = CGPoint(x: tail.x - cardSize.width * 0.5, y: tail.y - cardSize.height)
            case .bottom:
                candidateOrigin = CGPoint(x: tail.x - cardSize.width * 0.5, y: tail.y)
            }
            let clampedDirect = clampPositiveRect(
                CGRect(origin: candidateOrigin, size: cardSize),
                within: displayBounds,
                minSize: CGSize(width: min(cardSize.width, displayBounds.width), height: min(cardSize.height, displayBounds.height))
            )
            let overlapsExisting = occupiedCards.contains { $0.insetBy(dx: -3, dy: -3).intersects(clampedDirect) }
                || highlightRect.intersects(clampedDirect)
            if !overlapsExisting {
                calloutRect = clampedDirect
            } else {
                calloutRect = placeAdjacentCard(
                    desiredSize: cardSize,
                    around: highlightRect,
                    within: displayBounds,
                    avoiding: occupiedCards
                )
            }
        }

        // Compute arrowhead wings back toward tail (28 degrees spread) and clamp inside displayBounds.
        let dx = tail.x - tip.x
        let dy = tail.y - tip.y
        let dist = hypot(dx, dy)
        let ux = dist > 0.001 ? (dx / dist) : 0.0
        let uy = dist > 0.001 ? (dy / dist) : -1.0
        let px = -uy
        let py = ux

        let wingLength = min(12.0, max(6.0, dist * 0.34))
        let cosAngle: CGFloat = 0.8829476 // cos(28 deg)
        let sinAngle: CGFloat = 0.4694716 // sin(28 deg)

        let rawWingA = CGPoint(
            x: tip.x + wingLength * (cosAngle * ux + sinAngle * px),
            y: tip.y + wingLength * (cosAngle * uy + sinAngle * py)
        )
        let rawWingB = CGPoint(
            x: tip.x + wingLength * (cosAngle * ux - sinAngle * px),
            y: tip.y + wingLength * (cosAngle * uy - sinAngle * py)
        )

        return ResolvedArrowResult(
            tail: tail,
            tip: tip,
            wingA: clampPoint(rawWingA, within: displayBounds),
            wingB: clampPoint(rawWingB, within: displayBounds),
            calloutRect: calloutRect
        )
    }

    private static func estimateCalloutCardSize(
        for text: String,
        within displayBounds: CGRect
    ) -> CGSize {
        var estimatedTextWidth: CGFloat = 0
        for scalar in text.unicodeScalars {
            if scalar.value == 0x0A {
                continue
            }
            if scalar.value >= 0x2E80 {
                estimatedTextWidth += 13.5
            } else {
                estimatedTextWidth += 7.5
            }
        }
        let lineCount = max(1, min(2, Int(ceil(estimatedTextWidth / 236.0))))
        let singleLineClamped = min(236.0, max(64.0, estimatedTextWidth))
        let width = min(displayBounds.width, max(108.0, ceil(singleLineClamped + 44.0)))
        let height = min(displayBounds.height, CGFloat(lineCount == 1 ? 32 : 50))
        return CGSize(width: width, height: height)
    }

    private static func resolveSwatchCardDesiredSize(
        extraText: String?,
        within displayBounds: CGRect
    ) -> CGSize {
        let baseHeight: CGFloat = (extraText == nil) ? swatchCardDefaultSizePt.height : 84.0
        return CGSize(
            width: min(swatchCardDefaultSizePt.width, displayBounds.width),
            height: min(baseHeight, displayBounds.height)
        )
    }

    private static func placeAdjacentCard(
        desiredSize: CGSize,
        around targetRect: CGRect,
        within displayBounds: CGRect,
        avoiding occupiedCards: [CGRect]
    ) -> CGRect {
        let size = CGSize(
            width: min(max(8, desiredSize.width), displayBounds.width),
            height: min(max(8, desiredSize.height), displayBounds.height)
        )
        let gap: CGFloat = 8.0

        let candidateOrigins: [CGPoint] = [
            CGPoint(x: targetRect.minX, y: targetRect.maxY + gap),                           // Below-left
            CGPoint(x: targetRect.minX, y: targetRect.minY - gap - size.height),             // Above-left
            CGPoint(x: targetRect.maxX + gap, y: targetRect.midY - size.height * 0.5),       // Right-center
            CGPoint(x: targetRect.minX - gap - size.width, y: targetRect.midY - size.height * 0.5), // Left-center
            CGPoint(x: targetRect.maxX - size.width, y: targetRect.maxY + gap),              // Below-right
            CGPoint(x: targetRect.maxX - size.width, y: targetRect.minY - gap - size.height) // Above-right
        ]

        var bestFallback: CGRect?
        var bestOverlapScore = CGFloat.greatestFiniteMagnitude

        for origin in candidateOrigins {
            let raw = CGRect(origin: origin, size: size)
            let clamped = clampPositiveRect(raw, within: displayBounds, minSize: size)
            let targetOverlap = intersectionArea(clamped, targetRect)
            let cardOverlap = occupiedCards.reduce(CGFloat(0)) { acc, card in
                acc + intersectionArea(clamped, card.insetBy(dx: -4, dy: -4))
            }
            let totalOverlap = targetOverlap + cardOverlap
            if totalOverlap == 0 {
                return clamped
            }
            if totalOverlap < bestOverlapScore {
                bestOverlapScore = totalOverlap
                bestFallback = clamped
            }
        }

        return bestFallback ?? clampPositiveRect(
            CGRect(origin: CGPoint(x: targetRect.minX, y: targetRect.maxY + gap), size: size),
            within: displayBounds,
            minSize: size
        )
    }

    private static func boundingRectOfArrow(
        tail: CGPoint,
        tip: CGPoint,
        wingA: CGPoint?,
        wingB: CGPoint?,
        within displayBounds: CGRect
    ) -> CGRect {
        var pts = [tail, tip]
        if let wingA { pts.append(wingA) }
        if let wingB { pts.append(wingB) }
        let minX = pts.map(\.x).min() ?? tip.x
        let maxX = pts.map(\.x).max() ?? tip.x
        let minY = pts.map(\.y).min() ?? tip.y
        let maxY = pts.map(\.y).max() ?? tip.y
        let raw = CGRect(
            x: minX - 3.0,
            y: minY - 3.0,
            width: max(2.0, (maxX - minX) + 6.0),
            height: max(2.0, (maxY - minY) + 6.0)
        )
        return clampPositiveRect(raw, within: displayBounds, minSize: CGSize(width: 2, height: 2))
    }

    // MARK: - Pairwise-Disjoint 24x24 Top-Left Dismiss Badge Placement

    private static func resolveDisjointDismissRect(
        preferredAnchorRect: CGRect,
        contentEnvelope: CGRect,
        within displayBounds: CGRect,
        occupiedDismissRects: [CGRect]
    ) -> CGRect {
        let badgeW = dismissBadgeSizePt.width
        let badgeH = dismissBadgeSizePt.height

        let minX = ceil(displayBounds.minX)
        let minY = ceil(displayBounds.minY)
        let maxX = max(minX, floor(displayBounds.maxX - badgeW))
        let maxY = max(minY, floor(displayBounds.maxY - badgeH))

        func snapAndClampOrigin(_ raw: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(raw.x.rounded(), minX), maxX),
                y: min(max(raw.y.rounded(), minY), maxY)
            )
        }

        func isDisjoint(_ candidate: CGRect, clearance: CGFloat) -> Bool {
            let expanded = candidate.insetBy(dx: -clearance * 0.5, dy: -clearance * 0.5)
            return !occupiedDismissRects.contains { existing in
                expanded.intersects(existing)
            }
        }

        let idealOrigin = snapAndClampOrigin(
            CGPoint(x: preferredAnchorRect.minX - 10.0, y: preferredAnchorRect.minY - 10.0)
        )
        let idealRect = CGRect(origin: idealOrigin, size: dismissBadgeSizePt)
        if isDisjoint(idealRect, clearance: minimumDismissBadgeClearancePt) {
            return idealRect
        }

        let step = badgeW + minimumDismissBadgeClearancePt // 26 pt

        // 1. Perimeter candidates around preferredAnchorRect and contentEnvelope (keeping top-left preference first).
        var perimeterOrigins: [CGPoint] = []
        for k in 1...12 {
            let offset = CGFloat(k) * step
            perimeterOrigins.append(CGPoint(x: idealOrigin.x + offset, y: idealOrigin.y))
            perimeterOrigins.append(CGPoint(x: idealOrigin.x, y: idealOrigin.y + offset))
            perimeterOrigins.append(CGPoint(x: idealOrigin.x - offset, y: idealOrigin.y))
            perimeterOrigins.append(CGPoint(x: idealOrigin.x, y: idealOrigin.y - offset))
            perimeterOrigins.append(CGPoint(x: contentEnvelope.minX - 10.0 + offset, y: contentEnvelope.minY - 10.0))
        }
        for rawOrigin in perimeterOrigins {
            let clampedOrigin = snapAndClampOrigin(rawOrigin)
            let candidate = CGRect(origin: clampedOrigin, size: dismissBadgeSizePt)
            if isDisjoint(candidate, clearance: minimumDismissBadgeClearancePt) {
                return candidate
            }
        }

        // 2. Expanding shells around idealOrigin inside displayBounds.
        for radius in 1...32 {
            var shellCandidates: [CGPoint] = []
            for dy in -radius...radius {
                for dx in -radius...radius where max(abs(dx), abs(dy)) == radius {
                    let pt = snapAndClampOrigin(
                        CGPoint(
                            x: idealOrigin.x + CGFloat(dx) * step,
                            y: idealOrigin.y + CGFloat(dy) * step
                        )
                    )
                    shellCandidates.append(pt)
                }
            }
            shellCandidates.sort { lhs, rhs in
                squaredDistance(from: lhs, to: idealOrigin) < squaredDistance(from: rhs, to: idealOrigin)
            }
            for origin in shellCandidates {
                let candidate = CGRect(origin: origin, size: dismissBadgeSizePt)
                if isDisjoint(candidate, clearance: minimumDismissBadgeClearancePt) {
                    return candidate
                }
            }
        }

        // 3. Full deterministic grid scan across displayBounds sorted by distance to idealOrigin.
        var gridOrigins: [CGPoint] = []
        var scanY = minY
        while scanY <= maxY {
            var scanX = minX
            while scanX <= maxX {
                gridOrigins.append(CGPoint(x: scanX, y: scanY))
                scanX += (badgeW + 1.0)
            }
            scanY += (badgeH + 1.0)
        }
        gridOrigins.sort { lhs, rhs in
            squaredDistance(from: lhs, to: idealOrigin) < squaredDistance(from: rhs, to: idealOrigin)
        }
        for origin in gridOrigins {
            let candidate = CGRect(origin: origin, size: dismissBadgeSizePt)
            if isDisjoint(candidate, clearance: 0.0) {
                return candidate
            }
        }

        return idealRect
    }

    // MARK: - Low-Level Geometric Clamping Helpers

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

    private static func clampPoint(_ point: CGPoint, within bounds: CGRect) -> CGPoint {
        let x = point.x.isFinite ? min(max(point.x, bounds.minX), bounds.maxX) : bounds.midX
        let y = point.y.isFinite ? min(max(point.y, bounds.minY), bounds.maxY) : bounds.midY
        return CGPoint(x: x, y: y)
    }

    private static func clampPositiveRect(
        _ rect: CGRect,
        within bounds: CGRect,
        minSize: CGSize
    ) -> CGRect {
        guard isPositiveFiniteRect(bounds) else {
            return rect
        }
        let effMinW = min(max(1.0, minSize.width), bounds.width)
        let effMinH = min(max(1.0, minSize.height), bounds.height)

        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return CGRect(x: bounds.minX, y: bounds.minY, width: effMinW, height: effMinH)
        }

        let inter = rect.intersection(bounds)
        if !inter.isNull, inter.width >= effMinW, inter.height >= effMinH {
            return inter
        }

        let width = min(max(rect.width, effMinW), bounds.width)
        let height = min(max(rect.height, effMinH), bounds.height)
        let x = min(max(rect.minX, bounds.minX), bounds.maxX - width)
        let y = min(max(rect.minY, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let inter = lhs.intersection(rhs)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else {
            return 0
        }
        return inter.width * inter.height
    }

    private static func squaredDistance(from lhs: CGPoint, to rhs: CGPoint) -> CGFloat {
        let dx = lhs.x - rhs.x
        let dy = lhs.y - rhs.y
        return dx * dx + dy * dy
    }
}

public extension AnnotationGeometry {
    static let speculativePreviewBadgeSizePt = CGSize(width: 58, height: 18)
    static let speculativePreviewBadgeGapPt: CGFloat = 2.0

    /// Resolves a `SpeculativePreviewTarget` onto its owning `DisplayGeometryDescriptor`, intersecting
    /// `target.highlightRectQuartzPt` with `display.quartzFramePt`, verifying post-clamp
    /// `SpeculativePreviewGeometry.intersectionOverUnion(clampedHighlight, target.anchorRectQuartzPt) >= 0.65`
    /// (returning `nil` if an off-screen anchor cannot satisfy `IoU >= 0.65`), and clamping the non-interactive
    /// top-left `58x18 pt` `"Preview"` mono badge inside that display's Quartz bounds.
    static func resolveSpeculativePreviewRing(
        target: SpeculativePreviewTarget,
        displays: [DisplayGeometryDescriptor],
        renderedAtContinuousTicks: UInt64 = MonotonicTime.nowTicks()
    ) -> SpeculativePreviewRing? {
        let trimmedCandidateID = target.candidateID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidateID.isEmpty,
              isPositiveFiniteRect(target.anchorRectQuartzPt),
              isPositiveFiniteRect(target.highlightRectQuartzPt) else {
            return nil
        }

        let anchor = target.anchorRectQuartzPt.standardized
        let targetHighlight = target.highlightRectQuartzPt.standardized

        guard SpeculativePreviewGeometry.clampedHighlightRect(forAnchorQuartzPt: anchor) != nil,
              SpeculativePreviewGeometry.intersectionOverUnion(targetHighlight, anchor)
                >= SpeculativePreviewGeometry.minimumRequiredPreviewIoU else {
            return nil
        }

        let activeDisplays = displays.filter { isPositiveFiniteRect($0.quartzFramePt) }
        let resolvedDisplays = activeDisplays.isEmpty ? [fallbackPrimaryDisplayDescriptor()] : activeDisplays
        let display = selectDisplay(for: anchor, in: resolvedDisplays)
        let displayBounds = display.quartzFramePt

        let clampedHighlight = targetHighlight.intersection(displayBounds)
        guard isPositiveFiniteRect(clampedHighlight),
              SpeculativePreviewGeometry.intersectionOverUnion(clampedHighlight, anchor)
                >= SpeculativePreviewGeometry.minimumRequiredPreviewIoU else {
            return nil
        }

        let badgeSize = CGSize(
            width: min(speculativePreviewBadgeSizePt.width, displayBounds.width),
            height: min(speculativePreviewBadgeSizePt.height, displayBounds.height)
        )
        let badgeRect = resolveSpeculativePreviewBadgeRect(
            forHighlightRect: clampedHighlight,
            badgeSize: badgeSize,
            within: displayBounds
        )

        return SpeculativePreviewRing(
            utteranceID: target.utteranceID,
            snapshotEpoch: target.snapshotEpoch,
            candidateID: trimmedCandidateID,
            displayID: display.displayID,
            anchorRectQuartzPt: anchor,
            highlightRectQuartzPt: clampedHighlight,
            badgeRectQuartzPt: badgeRect,
            matchedTerm: target.matchedTerm,
            renderedAtContinuousTicks: renderedAtContinuousTicks
        )
    }

    private static func resolveSpeculativePreviewBadgeRect(
        forHighlightRect highlightRect: CGRect,
        badgeSize: CGSize,
        within displayBounds: CGRect
    ) -> CGRect {
        let aboveY = highlightRect.minY - badgeSize.height - speculativePreviewBadgeGapPt
        let belowY = highlightRect.maxY + speculativePreviewBadgeGapPt

        let rawY: CGFloat
        if aboveY >= displayBounds.minY {
            rawY = aboveY
        } else if belowY + badgeSize.height <= displayBounds.maxY {
            rawY = belowY
        } else {
            rawY = highlightRect.minY
        }

        let minX = displayBounds.minX
        let minY = displayBounds.minY
        let maxX = max(minX, displayBounds.maxX - badgeSize.width)
        let maxY = max(minY, displayBounds.maxY - badgeSize.height)

        let originX = min(max(highlightRect.minX.rounded(), minX), maxX)
        let originY = min(max(rawY.rounded(), minY), maxY)
        return CGRect(x: originX, y: originY, width: badgeSize.width, height: badgeSize.height)
    }
}
