import AppKit
import CoreGraphics
import QuartzCore
import SkydiveCore

/// Borderless, transparent, non-activating per-display overlay `NSPanel` sitting at `.statusBar` level.
///
/// INVARIANTS (`M2_PLAN.md` §1.1 #5, §3.7, §5.2, §7.1 #2–#3):
/// - `ignoresMouseEvents` is **permanently `true`** (never flipped) so canvas pixels never intercept target-app clicks.
/// - `canBecomeKey == false` and `canBecomeMain == false`.
/// - `SkydiveHUDPanel` sits at `.statusBar + 1` so HUD controls always order above overlay canvases and dismiss panels.
@MainActor
public final class SkydiveOverlayWindow: NSPanel {
    public static let overlayWindowLevel = NSWindow.Level.statusBar

    public private(set) var displayDescriptor: DisplayGeometryDescriptor
    public let canvasView: SkydiveOverlayCanvasView
    public private(set) var theme: SkydiveTheme

    public init(
        displayDescriptor: DisplayGeometryDescriptor,
        theme: SkydiveTheme = .dark
    ) {
        self.displayDescriptor = displayDescriptor
        self.theme = theme
        let canvas = SkydiveOverlayCanvasView(
            frame: NSRect(origin: .zero, size: displayDescriptor.appKitFramePt.size),
            displayQuartzOriginPt: displayDescriptor.quartzFramePt.origin,
            theme: theme
        )
        canvas.autoresizingMask = [.width, .height]
        self.canvasView = canvas

        super.init(
            contentRect: displayDescriptor.appKitFramePt,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        FontLoader.registerBundledFonts()
        configureOverlayPanelBehavior()
        self.contentView = canvas
        applyTheme(theme)
        setFrame(displayDescriptor.appKitFramePt, display: false)
    }

    override public var canBecomeKey: Bool {
        false
    }

    override public var canBecomeMain: Bool {
        false
    }

    /// Permanently `true` — rejects any attempt to disable click-through on the parent overlay canvas.
    override public var ignoresMouseEvents: Bool {
        get {
            super.ignoresMouseEvents
        }
        set {
            super.ignoresMouseEvents = true
        }
    }

    public var cgWindowID: UInt32? {
        windowNumber > 0 ? UInt32(windowNumber) : nil
    }

    public func updateDisplayDescriptor(_ updated: DisplayGeometryDescriptor) {
        self.displayDescriptor = updated
        if frame != updated.appKitFramePt {
            setFrame(updated.appKitFramePt, display: isVisible)
        }
        canvasView.updateDisplayOrigin(
            quartzOriginPt: updated.quartzFramePt.origin,
            sizePt: updated.quartzFramePt.size
        )
    }

    public func applyTheme(_ updatedTheme: SkydiveTheme) {
        self.theme = updatedTheme
        self.appearance = NSAppearance(named: (updatedTheme.scheme == .light) ? .aqua : .darkAqua)
        self.canvasView.theme = updatedTheme
    }

    public func setAnnotations(_ annotations: [ResolvedAnnotationItem], theme updatedTheme: SkydiveTheme? = nil) {
        if let updatedTheme {
            applyTheme(updatedTheme)
        }
        canvasView.setAnnotations(annotations, theme: updatedTheme)
    }

    public var speculativePreviewRing: SpeculativePreviewRing? {
        canvasView.speculativePreviewRing
    }

    public func setSpeculativePreview(
        _ ring: SpeculativePreviewRing?,
        theme updatedTheme: SkydiveTheme? = nil
    ) {
        if let updatedTheme {
            applyTheme(updatedTheme)
        }
        canvasView.setSpeculativePreview(ring, theme: updatedTheme)
    }

    private func configureOverlayPanelBehavior() {
        isReleasedWhenClosed = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        colorSpace = .sRGB
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        level = Self.overlayWindowLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        super.ignoresMouseEvents = true
        identifier = NSUserInterfaceItemIdentifier("skydive.overlay.parent.\(displayDescriptor.displayID)")
    }
}

/// Content view hosted inside each `24x24 pt` `SkydiveOverlayDismissPanel`.
///
/// Overrides `acceptsFirstMouse(for:) -> true`, `acceptsFirstResponder -> false`, and
/// `needsPanelToBecomeKey -> false` so clicking an `X` badge fires immediately from an inactive
/// non-key child panel without activating `Skydive.app` or disturbing target-app `keyWindow` focus.
@MainActor
public final class OverlayDismissButtonView: NSView {
    public let annotationID: String
    public private(set) var isHovered: Bool = false
    public private(set) var isPressed: Bool = false

    public var theme: SkydiveTheme {
        didSet {
            if oldValue != theme {
                needsDisplay = true
            }
        }
    }

    public var onDismissClicked: (() -> Void)?
    public var onHoverChanged: ((Bool) -> Void)?

    private var activeTrackingArea: NSTrackingArea?

    public init(
        annotationID: String = "",
        frame frameRect: NSRect = NSRect(origin: .zero, size: ResolvedAnnotationItem.dismissBadgeSizePt),
        theme: SkydiveTheme = .dark
    ) {
        self.annotationID = annotationID
        self.theme = theme
        super.init(frame: frameRect)

        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.isOpaque = false
        layer?.backgroundColor = CGColor.clear
        disableImplicitLayerAnimations()

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityTitle("X")
        setAccessibilityLabel("Dismiss Annotation")
        let idSuffix = annotationID.isEmpty ? "badge" : annotationID
        setAccessibilityIdentifier("overlay.dismiss.\(idSuffix)")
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

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public var acceptsFirstResponder: Bool {
        false
    }

    override public var needsPanelToBecomeKey: Bool {
        false
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let activeTrackingArea {
            removeTrackingArea(activeTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.activeTrackingArea = area
    }

    override public func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override public func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    override public func mouseDown(with event: NSEvent) {
        // Intentionally does NOT call super.mouseDown so AppKit never attempts window activation or drag.
        isPressed = true
        needsDisplay = true
    }

    override public func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        needsDisplay = true
        let localPoint = convert(event.locationInWindow, from: nil)
        if wasPressed, bounds.insetBy(dx: -3.0, dy: -3.0).contains(localPoint) {
            performDismissClick()
        }
    }

    override public func accessibilityPerformPress() -> Bool {
        performDismissClick()
        return true
    }

    public func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isHovered = hovered
        needsDisplay = true
        CATransaction.commit()
        onHoverChanged?(hovered)
    }

    public func performDismissClick() {
        onDismissClicked?()
    }

    override public func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else {
            return
        }
        ctx.clear(dirtyRect)

        let highlighted = isHovered || isPressed
        let fillToken = highlighted ? theme.surfacePrimary : theme.surfaceElevated
        let borderToken = highlighted ? theme.accentPink : theme.border
        let glyphToken = highlighted ? theme.accentPink : theme.inkPrimary

        let badgeRect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 6.0, cornerHeight: 6.0, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(fillToken.cgColor)
        ctx.addPath(badgePath)
        ctx.fillPath()

        ctx.setStrokeColor(borderToken.cgColor)
        ctx.setLineWidth(1.5)
        ctx.addPath(badgePath)
        ctx.strokePath()

        // Crisp centered X glyph
        let inset: CGFloat = 7.5
        let minX = bounds.minX + inset
        let maxX = bounds.maxX - inset
        let minY = bounds.minY + inset
        let maxY = bounds.maxY - inset

        ctx.setStrokeColor(glyphToken.cgColor)
        ctx.setLineWidth(2.0)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: minX, y: minY))
        ctx.addLine(to: CGPoint(x: maxX, y: maxY))
        ctx.move(to: CGPoint(x: maxX, y: minY))
        ctx.addLine(to: CGPoint(x: minX, y: maxY))
        ctx.strokePath()
        ctx.restoreGState()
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

/// Dedicated `24x24 pt` child `.nonactivatingPanel` attached per active annotation's top-left `dismissRectQuartzPt`.
///
/// Always mouse-enabled (`ignoresMouseEvents = false` permanently on its `24x24 pt` frame), race-free,
/// non-activating (`canBecomeKey == false`, `canBecomeMain == false`), hosting `OverlayDismissButtonView`.
@MainActor
public final class SkydiveOverlayDismissPanel: NSPanel {
    public let annotationID: String
    public private(set) var dismissRectQuartzPt: CGRect
    public let buttonView: OverlayDismissButtonView

    public var isHovered: Bool {
        buttonView.isHovered
    }

    public var onDismissClicked: ((String) -> Void)?

    public init(
        annotationID: String,
        dismissRectQuartzPt: CGRect,
        primaryScreenHeightPt: CGFloat = QuartzScreenGeometry.mainDisplayHeightPt(),
        theme: SkydiveTheme = .dark
    ) {
        let exactBadgeRectQuartz = CGRect(
            origin: dismissRectQuartzPt.origin,
            size: ResolvedAnnotationItem.dismissBadgeSizePt
        )
        let appKitFrame = QuartzScreenGeometry.appKitRect(
            fromQuartz: exactBadgeRectQuartz,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
        let button = OverlayDismissButtonView(
            annotationID: annotationID,
            frame: NSRect(origin: .zero, size: ResolvedAnnotationItem.dismissBadgeSizePt),
            theme: theme
        )
        button.autoresizingMask = [.width, .height]

        self.annotationID = annotationID
        self.dismissRectQuartzPt = exactBadgeRectQuartz
        self.buttonView = button

        super.init(
            contentRect: appKitFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureDismissPanelBehavior()
        self.contentView = button
        applyTheme(theme)
        setFrame(appKitFrame, display: false)

        button.onDismissClicked = { [weak self] in
            guard let self else {
                return
            }
            self.onDismissClicked?(self.annotationID)
        }
    }

    override public var canBecomeKey: Bool {
        false
    }

    override public var canBecomeMain: Bool {
        false
    }

    /// Permanently `false` on its exact `24x24 pt` frame so hover-`X` clicks never suffer cursor-polling races.
    override public var ignoresMouseEvents: Bool {
        get {
            super.ignoresMouseEvents
        }
        set {
            super.ignoresMouseEvents = false
        }
    }

    public var cgWindowID: UInt32? {
        windowNumber > 0 ? UInt32(windowNumber) : nil
    }

    public func frameQuartzPt(
        primaryScreenHeightPt: CGFloat = QuartzScreenGeometry.mainDisplayHeightPt()
    ) -> CGRect {
        QuartzScreenGeometry.quartzRect(
            fromAppKit: frame,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    public func updateDismissRect(
        _ updatedQuartzRect: CGRect,
        primaryScreenHeightPt: CGFloat = QuartzScreenGeometry.mainDisplayHeightPt()
    ) {
        let exactRect = CGRect(
            origin: updatedQuartzRect.origin,
            size: ResolvedAnnotationItem.dismissBadgeSizePt
        )
        self.dismissRectQuartzPt = exactRect
        let appKitFrame = QuartzScreenGeometry.appKitRect(
            fromQuartz: exactRect,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
        if frame != appKitFrame {
            setFrame(appKitFrame, display: isVisible)
        }
    }

    public func applyTheme(_ updatedTheme: SkydiveTheme) {
        self.appearance = NSAppearance(named: (updatedTheme.scheme == .light) ? .aqua : .darkAqua)
        self.buttonView.theme = updatedTheme
    }

    public func triggerDismiss() {
        buttonView.performDismissClick()
    }

    private func configureDismissPanelBehavior() {
        isReleasedWhenClosed = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        colorSpace = .sRGB
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        level = SkydiveOverlayWindow.overlayWindowLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        super.ignoresMouseEvents = false
        identifier = NSUserInterfaceItemIdentifier("skydive.overlay.dismiss.\(annotationID)")
    }
}
