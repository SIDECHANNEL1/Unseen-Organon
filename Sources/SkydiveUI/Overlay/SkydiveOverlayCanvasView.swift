import AppKit
import CoreGraphics
import QuartzCore
import SkydiveCore

/// Pure CoreGraphics / AppKit non-activating overlay canvas rendering all 5 `AnnotationSpec.Shape` kinds
/// (`circle`, `arrow`, `box`, `label`, `colorSwatch`) using 100% opaque `SkydiveTheme` tokens.
///
/// INVARIANTS (`M2_PLAN.md` §1.1 #5, §2.2, §3.7; `DESIGN.md` §6.1):
/// - Flipped coordinate space (`isFlipped == true`) matching global top-left Quartz points offset by `displayQuartzOriginPt`.
/// - Zero blur views, zero proportional-punctuation OpenType features, zero continuous animations.
/// - Respects Reduce Motion (`0 ms` transition duration; implicit `CALayer` animations disabled).
/// - Pass-through (`hitTest -> nil`, `acceptsFirstResponder == false`, `needsPanelToBecomeKey == false`).
@MainActor
public final class SkydiveOverlayCanvasView: NSView {
    public static let speculativePreviewDashPattern: [CGFloat] = [6.0, 4.0]
    public static let speculativePreviewRingLineWidthPt: CGFloat = 2.0
    public static let speculativePreviewCasingLineWidthPt: CGFloat = 4.0
    public static let speculativePreviewMaxCornerRadiusPt: CGFloat = 8.0

    public private(set) var displayQuartzOriginPt: CGPoint
    public private(set) var annotations: [ResolvedAnnotationItem] = []
    public private(set) var speculativePreviewRing: SpeculativePreviewRing?

    public var theme: SkydiveTheme {
        didSet {
            if oldValue != theme {
                needsDisplay = true
            }
        }
    }

    public var reduceMotionOverride: Bool?

    public init(
        frame frameRect: NSRect,
        displayQuartzOriginPt: CGPoint = .zero,
        theme: SkydiveTheme = .dark,
        reduceMotionOverride: Bool? = nil
    ) {
        self.displayQuartzOriginPt = displayQuartzOriginPt
        self.theme = theme
        self.reduceMotionOverride = reduceMotionOverride
        super.init(frame: frameRect)

        FontLoader.registerBundledFonts()
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.isOpaque = false
        layer?.backgroundColor = CGColor.clear
        disableImplicitLayerAnimations()
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override public var isFlipped: Bool {
        true
    }

    override public var isOpaque: Bool {
        false
    }

    override public var acceptsFirstResponder: Bool {
        false
    }

    override public var needsPanelToBecomeKey: Bool {
        false
    }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public var isReduceMotionEffective: Bool {
        reduceMotionOverride ?? SkydiveTheme.isSystemReduceMotionEnabled
    }

    public var effectiveTransitionDurationMs: Int {
        Self.transitionDurationMs(reduceMotion: isReduceMotionEffective)
    }

    public static func transitionDurationMs(reduceMotion: Bool) -> Int {
        SkydiveTheme.transitionDurationMs(reduceMotion: reduceMotion)
    }

    public func updateDisplayOrigin(quartzOriginPt: CGPoint, sizePt: CGSize) {
        self.displayQuartzOriginPt = quartzOriginPt
        if frame.size != sizePt {
            setFrameSize(sizePt)
        }
        needsDisplay = true
    }

    public func setAnnotations(_ updated: [ResolvedAnnotationItem], theme updatedTheme: SkydiveTheme? = nil) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let updatedTheme {
            self.theme = updatedTheme
        }
        self.annotations = updated
        disableImplicitLayerAnimations()
        needsDisplay = true
        CATransaction.commit()
    }

    public func setSpeculativePreview(
        _ ring: SpeculativePreviewRing?,
        theme updatedTheme: SkydiveTheme? = nil
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let updatedTheme {
            self.theme = updatedTheme
        }
        self.speculativePreviewRing = ring
        disableImplicitLayerAnimations()
        needsDisplay = true
        CATransaction.commit()
    }

    /// Converts a global top-left Quartz point into this view's flipped local coordinates.
    public func localPoint(fromQuartz quartzPt: CGPoint) -> CGPoint {
        CGPoint(
            x: quartzPt.x - displayQuartzOriginPt.x,
            y: quartzPt.y - displayQuartzOriginPt.y
        )
    }

    /// Converts a global top-left Quartz rect into this view's flipped local coordinates.
    public func localRect(fromQuartz quartzRect: CGRect) -> CGRect {
        CGRect(
            x: quartzRect.origin.x - displayQuartzOriginPt.x,
            y: quartzRect.origin.y - displayQuartzOriginPt.y,
            width: quartzRect.size.width,
            height: quartzRect.size.height
        )
    }

    /// Deterministically rasterizes the canvas into an exact sRGB `CGImage` (`1x` or `2x` scale)
    /// for offline pixel-exact swatch sRGB verification without requiring WindowServer screen capture.
    public func renderToSRGBImage(scaleFactor: CGFloat = 1.0) -> CGImage? {
        let resolvedScale = max(1.0, scaleFactor)
        let pixelWidth = max(1, Int((bounds.width * resolvedScale).rounded()))
        let pixelHeight = max(1, Int((bounds.height * resolvedScale).rounded()))
        guard let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgContext = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: pixelWidth * 4,
                  space: srgbSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        cgContext.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        // Flip CoreGraphics context (+Y down, top-left origin) to match `isFlipped == true`.
        cgContext.translateBy(x: 0, y: CGFloat(pixelHeight))
        cgContext.scaleBy(x: resolvedScale, y: -resolvedScale)

        let graphicsContext = NSGraphicsContext(cgContext: cgContext, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        renderContent(in: cgContext)
        NSGraphicsContext.restoreGraphicsState()

        return cgContext.makeImage()
    }

    override public func draw(_ dirtyRect: NSRect) {
        guard let cgContext = NSGraphicsContext.current?.cgContext else {
            return
        }
        cgContext.clear(dirtyRect)
        guard !annotations.isEmpty || speculativePreviewRing != nil else {
            return
        }
        renderContent(in: cgContext)
    }

    // MARK: - Shape Rendering (100% Opaque Tokens, Zero Blur)

    private func renderContent(in ctx: CGContext) {
        renderAllAnnotations(in: ctx)
        if let speculativePreviewRing {
            ctx.saveGState()
            renderSpeculativePreviewRing(speculativePreviewRing, in: ctx)
            ctx.restoreGState()
        }
    }

    private func renderSpeculativePreviewRing(
        _ ring: SpeculativePreviewRing,
        in ctx: CGContext
    ) {
        let highlightLocal = localRect(fromQuartz: ring.highlightRectQuartzPt)
        if highlightLocal.width > 0, highlightLocal.height > 0 {
            let minSide = min(highlightLocal.width, highlightLocal.height)
            let cornerRadius = min(Self.speculativePreviewMaxCornerRadiusPt, minSide * 0.25)
            let ringPath = CGPath(
                roundedRect: highlightLocal,
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )

            ctx.saveGState()
            ctx.setLineCap(.butt)
            ctx.setLineJoin(.round)
            ctx.setLineDash(phase: 0, lengths: Self.speculativePreviewDashPattern)

            // Outer opaque contrast casing
            ctx.setStrokeColor(srgbCGColor(for: theme.surfacePrimary))
            ctx.setLineWidth(Self.speculativePreviewCasingLineWidthPt)
            ctx.addPath(ringPath)
            ctx.strokePath()

            // Primary dashed opaque accentCyan preview ring
            ctx.setStrokeColor(srgbCGColor(for: theme.accentCyan))
            ctx.setLineWidth(Self.speculativePreviewRingLineWidthPt)
            ctx.addPath(ringPath)
            ctx.strokePath()
            ctx.restoreGState()
        }

        drawSpeculativePreviewBadge(localRect(fromQuartz: ring.badgeRectQuartzPt), in: ctx)
    }

    private func drawSpeculativePreviewBadge(
        _ rawRect: CGRect,
        in ctx: CGContext
    ) {
        let badgeRect = rawRect.integral
        guard badgeRect.width >= 12, badgeRect.height >= 10 else {
            return
        }
        let strokeRect = badgeRect.insetBy(dx: 0.75, dy: 0.75)
        guard strokeRect.width > 0, strokeRect.height > 0 else {
            return
        }
        let cornerRadius = min(9.0, min(strokeRect.width, strokeRect.height) * 0.5)
        let pillPath = CGPath(
            roundedRect: strokeRect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        ctx.saveGState()
        ctx.setFillColor(srgbCGColor(for: theme.surfaceElevated))
        ctx.addPath(pillPath)
        ctx.fillPath()

        ctx.setStrokeColor(srgbCGColor(for: theme.accentCyan))
        ctx.setLineWidth(1.5)
        ctx.addPath(pillPath)
        ctx.strokePath()
        ctx.restoreGState()

        let label = SpeculativePreviewRing.badgeLabel as NSString
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: FontLoader.monoNSFont(size: 10),
            .foregroundColor: srgbNSColor(for: theme.inkPrimary),
            .paragraphStyle: paragraph
        ]
        let textSize = label.size(withAttributes: attrs)
        let drawRect = CGRect(
            x: badgeRect.minX,
            y: badgeRect.minY + max(0, (badgeRect.height - textSize.height) * 0.5),
            width: badgeRect.width,
            height: min(badgeRect.height, ceil(textSize.height))
        )
        label.draw(in: drawRect, withAttributes: attrs)
    }

    private func renderAllAnnotations(in ctx: CGContext) {
        for item in annotations {
            ctx.saveGState()
            renderAnnotation(item, in: ctx)
            ctx.restoreGState()
        }
    }

    private func renderAnnotation(_ item: ResolvedAnnotationItem, in ctx: CGContext) {
        let foregroundToken = AnnotationGeometry.parseHexColor(item.resolvedForegroundHex) ?? theme.accentCyan
        let backgroundToken = item.resolvedBackgroundHex.flatMap { AnnotationGeometry.parseHexColor($0) }
        let highlightLocal = localRect(fromQuartz: item.highlightRectQuartzPt)

        switch item.spec.shape {
        case .circle:
            drawCircleHighlight(highlightLocal, accent: foregroundToken, in: ctx)
            drawNumberBadge(
                number: item.badgeNumber,
                near: CGPoint(x: highlightLocal.maxX - 10, y: highlightLocal.minY - 10),
                accent: foregroundToken,
                in: ctx
            )
            if let calloutQuartz = item.calloutCardRectQuartzPt,
               let text = nonEmptySpecText(item.spec) {
                drawCalloutCard(
                    localRect(fromQuartz: calloutQuartz),
                    badgeNumber: item.badgeNumber,
                    text: text,
                    accent: foregroundToken,
                    customBackground: backgroundToken,
                    in: ctx
                )
            }

        case .box:
            drawBoxHighlight(highlightLocal, accent: foregroundToken, lineWidth: 2.5, in: ctx)
            drawNumberBadge(
                number: item.badgeNumber,
                near: CGPoint(x: highlightLocal.maxX - 10, y: highlightLocal.minY - 10),
                accent: foregroundToken,
                in: ctx
            )
            if let calloutQuartz = item.calloutCardRectQuartzPt,
               let text = nonEmptySpecText(item.spec) {
                drawCalloutCard(
                    localRect(fromQuartz: calloutQuartz),
                    badgeNumber: item.badgeNumber,
                    text: text,
                    accent: foregroundToken,
                    customBackground: backgroundToken,
                    in: ctx
                )
            }

        case .arrow:
            drawBoxHighlight(highlightLocal, accent: foregroundToken, lineWidth: 2.0, in: ctx)
            if let tailQ = item.arrowTailQuartzPt,
               let tipQ = item.arrowTipQuartzPt {
                let tailL = localPoint(fromQuartz: tailQ)
                let tipL = localPoint(fromQuartz: tipQ)
                let wingAL = item.arrowWingAQuartzPt.map { localPoint(fromQuartz: $0) }
                let wingBL = item.arrowWingBQuartzPt.map { localPoint(fromQuartz: $0) }
                drawArrow(
                    tail: tailL,
                    tip: tipL,
                    wingA: wingAL,
                    wingB: wingBL,
                    accent: foregroundToken,
                    in: ctx
                )
                if item.calloutCardRectQuartzPt == nil {
                    drawNumberBadge(
                        number: item.badgeNumber,
                        near: tailL,
                        accent: foregroundToken,
                        in: ctx
                    )
                }
            }
            if let calloutQuartz = item.calloutCardRectQuartzPt {
                let labelText = nonEmptySpecText(item.spec) ?? "#\(item.badgeNumber)"
                drawCalloutCard(
                    localRect(fromQuartz: calloutQuartz),
                    badgeNumber: item.badgeNumber,
                    text: labelText,
                    accent: foregroundToken,
                    customBackground: backgroundToken,
                    in: ctx
                )
            }

        case .label:
            drawBoxHighlight(highlightLocal, accent: foregroundToken, lineWidth: 2.0, in: ctx)
            let cardQuartz = item.calloutCardRectQuartzPt ?? item.highlightRectQuartzPt
            let labelText = nonEmptySpecText(item.spec) ?? "#\(item.badgeNumber)"
            drawCalloutCard(
                localRect(fromQuartz: cardQuartz),
                badgeNumber: item.badgeNumber,
                text: labelText,
                accent: foregroundToken,
                customBackground: backgroundToken,
                in: ctx
            )

        case .colorSwatch:
            drawBoxHighlight(highlightLocal, accent: foregroundToken, lineWidth: 2.0, in: ctx)
            let swatchQuartz = item.swatchCardRectQuartzPt ?? item.highlightRectQuartzPt
            drawColorSwatchCard(
                localRect(fromQuartz: swatchQuartz),
                item: item,
                foregroundToken: foregroundToken,
                backgroundToken: backgroundToken ?? theme.surfaceElevated,
                in: ctx
            )
        }
    }

    private func drawCircleHighlight(
        _ rect: CGRect,
        accent: SkydiveColorToken,
        in ctx: CGContext
    ) {
        guard rect.width > 1, rect.height > 1 else {
            return
        }
        ctx.saveGState()
        // Outer opaque contrast casing
        ctx.setStrokeColor(srgbCGColor(for: theme.surfacePrimary))
        ctx.setLineWidth(5.0)
        ctx.strokeEllipse(in: rect)

        // Primary opaque accent ring
        ctx.setStrokeColor(srgbCGColor(for: accent))
        ctx.setLineWidth(3.0)
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()
    }

    private func drawBoxHighlight(
        _ rect: CGRect,
        accent: SkydiveColorToken,
        lineWidth: CGFloat,
        in ctx: CGContext
    ) {
        guard rect.width > 1, rect.height > 1 else {
            return
        }
        let radius = min(6.0, min(rect.width, rect.height) * 0.25)
        let path = CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        ctx.saveGState()
        ctx.setStrokeColor(srgbCGColor(for: theme.surfacePrimary))
        ctx.setLineWidth(lineWidth + 2.0)
        ctx.addPath(path)
        ctx.strokePath()

        ctx.setStrokeColor(srgbCGColor(for: accent))
        ctx.setLineWidth(lineWidth)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawArrow(
        tail: CGPoint,
        tip: CGPoint,
        wingA: CGPoint?,
        wingB: CGPoint?,
        accent: SkydiveColorToken,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Casing pass
        ctx.setStrokeColor(srgbCGColor(for: theme.surfacePrimary))
        ctx.setLineWidth(5.0)
        ctx.move(to: tail)
        ctx.addLine(to: tip)
        if let wingA, let wingB {
            ctx.move(to: wingA)
            ctx.addLine(to: tip)
            ctx.addLine(to: wingB)
        }
        ctx.strokePath()

        // Accent pass
        ctx.setStrokeColor(srgbCGColor(for: accent))
        ctx.setLineWidth(3.0)
        ctx.move(to: tail)
        ctx.addLine(to: tip)
        if let wingA, let wingB {
            ctx.move(to: wingA)
            ctx.addLine(to: tip)
            ctx.addLine(to: wingB)
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawNumberBadge(
        number: Int,
        near centerPt: CGPoint,
        accent: SkydiveColorToken,
        in ctx: CGContext
    ) {
        let badgeSize: CGFloat = 20.0
        let clampedX = min(max(centerPt.x - badgeSize * 0.5, bounds.minX + 1), max(bounds.minX + 1, bounds.maxX - badgeSize - 1))
        let clampedY = min(max(centerPt.y - badgeSize * 0.5, bounds.minY + 1), max(bounds.minY + 1, bounds.maxY - badgeSize - 1))
        let badgeRect = CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: badgeSize, height: badgeSize)
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 10, cornerHeight: 10, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(srgbCGColor(for: theme.surfacePrimary))
        ctx.addPath(path)
        ctx.fillPath()

        ctx.setStrokeColor(srgbCGColor(for: accent))
        ctx.setLineWidth(1.5)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        let label = "\(number)" as NSString
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: FontLoader.monoNSFont(size: 11),
            .foregroundColor: srgbNSColor(for: theme.inkPrimary),
            .paragraphStyle: paragraph
        ]
        let textSize = label.size(withAttributes: attrs)
        let drawRect = CGRect(
            x: badgeRect.minX,
            y: badgeRect.minY + max(0, (badgeRect.height - textSize.height) * 0.5),
            width: badgeRect.width,
            height: ceil(textSize.height)
        )
        label.draw(in: drawRect, withAttributes: attrs)
    }

    private func drawCalloutCard(
        _ rawRect: CGRect,
        badgeNumber: Int,
        text: String,
        accent: SkydiveColorToken,
        customBackground: SkydiveColorToken?,
        in ctx: CGContext
    ) {
        let cardRect = rawRect.integral
        guard cardRect.width >= 16, cardRect.height >= 16 else {
            return
        }
        let fillToken = customBackground ?? theme.surfaceElevated
        let inkToken = pickReadableInk(against: fillToken)
        let path = CGPath(roundedRect: cardRect, cornerWidth: 6, cornerHeight: 6, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(srgbCGColor(for: fillToken))
        ctx.addPath(path)
        ctx.fillPath()

        ctx.setStrokeColor(srgbCGColor(for: accent))
        ctx.setLineWidth(1.5)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        let chipText = "#\(badgeNumber)" as NSString
        let chipAttrs: [NSAttributedString.Key: Any] = [
            .font: FontLoader.monoNSFont(size: 11),
            .foregroundColor: srgbNSColor(for: accent)
        ]
        let chipSize = chipText.size(withAttributes: chipAttrs)
        let chipOrigin = CGPoint(
            x: cardRect.minX + 8,
            y: cardRect.minY + max(4, (cardRect.height - chipSize.height) * 0.5)
        )
        chipText.draw(at: chipOrigin, withAttributes: chipAttrs)

        let bodyOriginX = chipOrigin.x + ceil(chipSize.width) + 6
        let availableBodyWidth = max(12, cardRect.maxX - bodyOriginX - 8)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: FontLoader.bodyNSFont(size: 12, weight: .semiBold),
            .foregroundColor: srgbNSColor(for: inkToken),
            .paragraphStyle: paragraph
        ]
        let bodyNSString = text as NSString
        let measured = bodyNSString.boundingRect(
            with: NSSize(width: availableBodyWidth, height: cardRect.height - 8),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: bodyAttrs
        )
        let bodyRect = CGRect(
            x: bodyOriginX,
            y: cardRect.minY + max(4, (cardRect.height - ceil(measured.height)) * 0.5),
            width: availableBodyWidth,
            height: min(cardRect.height - 6, ceil(measured.height) + 2)
        )
        bodyNSString.draw(in: bodyRect, withAttributes: bodyAttrs)
    }

    /// Draws the opaque `.colorSwatch` preview card containing crisp integral-pixel sRGB tiles for BOTH
    /// `foregroundToken` and `backgroundToken` (`0` channel delta) alongside hex and WCAG contrast readout.
    private func drawColorSwatchCard(
        _ rawRect: CGRect,
        item: ResolvedAnnotationItem,
        foregroundToken: SkydiveColorToken,
        backgroundToken: SkydiveColorToken,
        in ctx: CGContext
    ) {
        let cardRect = rawRect.integral
        guard cardRect.width >= 24, cardRect.height >= 24 else {
            return
        }
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 6, cornerHeight: 6, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(srgbCGColor(for: theme.surfacePrimary))
        ctx.addPath(cardPath)
        ctx.fillPath()

        ctx.setStrokeColor(srgbCGColor(for: theme.border))
        ctx.setLineWidth(1.5)
        ctx.addPath(cardPath)
        ctx.strokePath()

        // Crisp integral-pixel solid sRGB swatch tiles (zero antialiasing bleed inside the tiles).
        let swatchTop = cardRect.minY + 8
        let swatchHeight = max(12, min(48, cardRect.height - 16)).rounded()
        let tileWidth = max(10, min(28, floor((cardRect.width - 24) * 0.2))).rounded()

        let fgTileRect = CGRect(
            x: cardRect.minX + 8,
            y: swatchTop,
            width: tileWidth,
            height: swatchHeight
        ).integral
        let bgTileRect = CGRect(
            x: fgTileRect.maxX + 2,
            y: swatchTop,
            width: tileWidth,
            height: swatchHeight
        ).integral

        ctx.setShouldAntialias(false)
        ctx.setFillColor(srgbCGColor(for: foregroundToken))
        ctx.fill(fgTileRect)
        ctx.setFillColor(srgbCGColor(for: backgroundToken))
        ctx.fill(bgTileRect)
        ctx.setShouldAntialias(true)

        // 1 pt outer border around combined swatch pair
        let combinedTiles = fgTileRect.union(bgTileRect).insetBy(dx: -0.5, dy: -0.5)
        ctx.setStrokeColor(srgbCGColor(for: theme.border))
        ctx.setLineWidth(1.0)
        ctx.stroke(combinedTiles)
        ctx.restoreGState()

        let textX = bgTileRect.maxX + 8
        let textMaxW = max(16, cardRect.maxX - textX - 8)
        let monoPrimaryAttrs: [NSAttributedString.Key: Any] = [
            .font: FontLoader.monoNSFont(size: 11),
            .foregroundColor: srgbNSColor(for: theme.inkPrimary)
        ]
        let monoSecondaryAttrs: [NSAttributedString.Key: Any] = [
            .font: FontLoader.monoNSFont(size: 11),
            .foregroundColor: srgbNSColor(for: theme.inkSecondary)
        ]
        let contrastAttrs: [NSAttributedString.Key: Any] = [
            .font: FontLoader.monoNSFont(size: 11),
            .foregroundColor: srgbNSColor(for: theme.accentCyan)
        ]

        let fgLine = "FG \(foregroundToken.hex)" as NSString
        let bgLine = "BG \(backgroundToken.hex)" as NSString
        let ratioString = item.contrastRatioText
            ?? AnnotationGeometry.formattedContrastRatio(between: foregroundToken, and: backgroundToken)
        let ratioLine = "WCAG \(ratioString)" as NSString

        fgLine.draw(
            in: CGRect(x: textX, y: cardRect.minY + 7, width: textMaxW, height: 15),
            withAttributes: monoPrimaryAttrs
        )
        bgLine.draw(
            in: CGRect(x: textX, y: cardRect.minY + 23, width: textMaxW, height: 15),
            withAttributes: monoSecondaryAttrs
        )
        ratioLine.draw(
            in: CGRect(x: textX, y: cardRect.minY + 39, width: textMaxW, height: 15),
            withAttributes: contrastAttrs
        )

        if let note = nonEmptySpecText(item.spec), cardRect.height >= 72 {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let noteAttrs: [NSAttributedString.Key: Any] = [
                .font: FontLoader.bodyNSFont(size: 11, weight: .medium),
                .foregroundColor: srgbNSColor(for: theme.inkPrimary),
                .paragraphStyle: paragraph
            ]
            (note as NSString).draw(
                in: CGRect(x: textX, y: cardRect.minY + 55, width: textMaxW, height: 18),
                withAttributes: noteAttrs
            )
        }
    }

    // MARK: - Helpers

    private func nonEmptySpecText(_ spec: AnnotationSpec) -> String? {
        guard let trimmed = spec.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func pickReadableInk(against surface: SkydiveColorToken) -> SkydiveColorToken {
        let primaryContrast = theme.inkPrimary.contrastRatio(against: surface)
        if primaryContrast >= 4.5 {
            return theme.inkPrimary
        }
        let darkInk = SkydiveTheme.light.inkPrimary
        let lightInk = SkydiveTheme.dark.inkPrimary
        return (darkInk.contrastRatio(against: surface) >= lightInk.contrastRatio(against: surface))
            ? darkInk
            : lightInk
    }

    private func srgbCGColor(for token: SkydiveColorToken) -> CGColor {
        CGColor(
            srgbRed: CGFloat(token.redByte) / 255.0,
            green: CGFloat(token.greenByte) / 255.0,
            blue: CGFloat(token.blueByte) / 255.0,
            alpha: 1.0
        )
    }

    private func srgbNSColor(for token: SkydiveColorToken) -> NSColor {
        NSColor(
            srgbRed: CGFloat(token.redByte) / 255.0,
            green: CGFloat(token.greenByte) / 255.0,
            blue: CGFloat(token.blueByte) / 255.0,
            alpha: 1.0
        )
    }

    private func disableImplicitLayerAnimations() {
        guard let layer else {
            return
        }
        let nullAction = NSNull()
        layer.actions = [
            "contents": nullAction,
            "bounds": nullAction,
            "position": nullAction,
            "opacity": nullAction,
            "backgroundColor": nullAction,
            "sublayers": nullAction,
            "onOrderIn": nullAction,
            "onOrderOut": nullAction
        ]
    }
}
