import AppKit
import CoreGraphics
import QuartzCore
import SkydiveCore
import SkydiveOrchestrator
import SwiftUI

public enum HUDBannerAccessibilityID {
    public static let statePill = "hud.header.statePill"
    public static let bannerContainer = "hud.stateBanner"
    public static let bannerTitle = "banner.title"
    public static let bannerDetailNotice = "banner.detailNotice"

    public static let selectModel = "hud.banner.action.selectModel"
    public static let signInOrUpdateKey = "hud.banner.action.signInOrUpdateKey"
    public static let openPrivacySettings = "hud.banner.action.openPrivacySettings"
    public static let openSystemSettings = "hud.banner.action.openSystemSettings"
    public static let recheckReadiness = "hud.banner.action.recheckReadiness"
    public static let installSpeechPack = "hud.banner.action.installSpeechPack"
    public static let switchToTextCmdD = "hud.banner.action.switchToTextCmdD"
    public static let resume = "hud.banner.action.resume"
    public static let resumeTaskOnlyMuted = "hud.banner.action.resumeTaskOnlyMuted"
    public static let stop = "hud.banner.action.stop"
    public static let approveOnce = "hud.banner.action.approveOnce"
    public static let cancelReview = "hud.banner.action.cancelReview"

    /// Canonical Milestone 1b §6.2 non-modal HUD banner action controls.
    public static let allM1bBannerActionControls: [InlineControlID] = [
        .selectModel,
        .signInOrUpdateKey,
        .openPrivacySettings,
        .openSystemSettings,
        .recheckReadiness,
        .installSpeechPack,
        .switchToTextCmdD,
        .resume,
        .resumeTaskOnlyMuted,
        .stopInline
    ]

    public static func actionIdentifier(for control: InlineControlID) -> String {
        switch control {
        case .selectModel:
            return selectModel
        case .signInOrUpdateKey:
            return signInOrUpdateKey
        case .openPrivacySettings:
            return openPrivacySettings
        case .openSystemSettings:
            return openSystemSettings
        case .recheckReadiness:
            return recheckReadiness
        case .installSpeechPack:
            return installSpeechPack
        case .switchToTextCmdD:
            return switchToTextCmdD
        case .resume:
            return resume
        case .resumeTaskOnlyMuted:
            return resumeTaskOnlyMuted
        case .stopInline, .stopPink:
            return stop
        case .approveOnce:
            return approveOnce
        case .cancelReview:
            return cancelReview
        case .composer:
            return "hud.input.composer"
        case .modalityToggle:
            return "hud.input.modalityToggle"
        case .muteMic, .unmuteMic:
            return "hud.input.micMuteButton"
        case .modelSelector:
            return "hud.input.modelButton"
        }
    }
}

@MainActor
private final class NonActivatingHUDHostingView<Content: View>: NSHostingView<Content> {
    override var needsPanelToBecomeKey: Bool {
        false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
private final class HUDAXGroupView: NSView {
    init(
        identifier: String,
        role: NSAccessibility.Role = .group,
        label: String,
        frame: NSRect
    ) {
        super.init(frame: frame)
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(role)
        self.setAccessibilityLabel(label)
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var needsPanelToBecomeKey: Bool {
        false
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {}

    override func accessibilityChildren() -> [Any]? {
        subviews
    }

    func replaceAXChildren(_ children: [NSView]) {
        for existing in subviews {
            existing.removeFromSuperview()
        }
        for child in children {
            addSubview(child)
        }
    }
}

@MainActor
private final class HUDAXTextView: NSView {
    init(
        identifier: String,
        text: String,
        frame: NSRect
    ) {
        super.init(frame: frame)
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.staticText)
        self.setAccessibilityLabel(text)
        self.setAccessibilityTitle(text)
        self.setAccessibilityValue(text)
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var needsPanelToBecomeKey: Bool {
        false
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {}
}

@MainActor
private final class HUDAXButtonView: NSButton {
    private let actionHandler: () -> Void

    init(
        identifier: String,
        label: String,
        frame: NSRect,
        actionHandler: @escaping () -> Void
    ) {
        self.actionHandler = actionHandler
        super.init(frame: frame)
        self.title = label
        self.isBordered = false
        self.isEnabled = true
        self.refusesFirstResponder = true
        self.target = self
        self.action = #selector(invokeAction)
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.button)
        self.setAccessibilityTitle(label)
        self.setAccessibilityLabel(label)
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var needsPanelToBecomeKey: Bool {
        false
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {}

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else {
            return false
        }
        actionHandler()
        return true
    }

    @objc
    private func invokeAction() {
        guard isEnabled else {
            return
        }
        actionHandler()
    }
}

@MainActor
private final class HUDAXPassThroughContainerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var needsPanelToBecomeKey: Bool {
        false
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {}
}

@MainActor
private final class HUDPanelAccessibleContentView: NSView {
    private struct SyncedAXSignature: Equatable {
        let hudPillLabel: String
        let banner: SessionStateBannerDescriptor?
        let size: CGSize
    }

    let hostingView: NonActivatingHUDHostingView<SkydiveHUDView>
    private let axSupplementRoot: HUDAXPassThroughContainerView
    private weak var coordinator: (any SessionCoordinating)?
    private weak var ownerPanel: SkydiveHUDPanel?
    private var lastSignature: SyncedAXSignature?

    init(
        frame: NSRect,
        rootView: SkydiveHUDView,
        coordinator: any SessionCoordinating,
        ownerPanel: SkydiveHUDPanel
    ) {
        self.hostingView = NonActivatingHUDHostingView(rootView: rootView)
        self.axSupplementRoot = HUDAXPassThroughContainerView(frame: NSRect(origin: .zero, size: frame.size))
        self.coordinator = coordinator
        self.ownerPanel = ownerPanel

        super.init(frame: frame)
        self.setAccessibilityElement(false)

        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)

        axSupplementRoot.frame = bounds
        axSupplementRoot.autoresizingMask = [.width, .height]
        addSubview(axSupplementRoot)

        synchronizeAccessibilityHierarchy(force: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var needsPanelToBecomeKey: Bool {
        false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    var fittingContentHeight: CGFloat {
        hostingView.layoutSubtreeIfNeeded()
        return hostingView.fittingSize.height
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
        axSupplementRoot.frame = bounds
        synchronizeAccessibilityHierarchy(force: false)
    }

    override func accessibilityChildren() -> [Any]? {
        synchronizeAccessibilityHierarchy(force: false)
        var combined: [Any] = hostingView.accessibilityChildren() ?? []
        combined.append(contentsOf: axSupplementRoot.subviews)
        return combined
    }

    func synchronizeAccessibilityHierarchy(force: Bool) {
        guard let coordinator else {
            return
        }
        let layout = SkydiveHUDLayoutDescriptor.resolve(from: coordinator)
        let normalizedSize = CGSize(
            width: max(bounds.width, 320),
            height: max(bounds.height, 140)
        )
        let signature = SyncedAXSignature(
            hudPillLabel: layout.hudPillLabel,
            banner: layout.bannerDescriptor,
            size: normalizedSize
        )
        if !force, signature == lastSignature {
            return
        }
        lastSignature = signature

        for existing in axSupplementRoot.subviews {
            existing.removeFromSuperview()
        }

        let pillNode = HUDAXTextView(
            identifier: HUDBannerAccessibilityID.statePill,
            text: layout.hudPillLabel,
            frame: NSRect(x: 12, y: max(8, normalizedSize.height - 36), width: 220, height: 24)
        )
        axSupplementRoot.addSubview(pillNode)

        guard let banner = layout.bannerDescriptor else {
            return
        }

        let bannerRect = NSRect(
            x: 12,
            y: 56,
            width: max(280, normalizedSize.width - 24),
            height: 68
        )
        let bannerGroup = HUDAXGroupView(
            identifier: HUDBannerAccessibilityID.bannerContainer,
            role: .group,
            label: banner.title,
            frame: bannerRect
        )

        var bannerChildren: [NSView] = [
            HUDAXTextView(
                identifier: HUDBannerAccessibilityID.bannerTitle,
                text: banner.title,
                frame: NSRect(x: 10, y: 40, width: max(180, bannerRect.width - 20), height: 20)
            )
        ]

        if let detail = banner.detailNotice {
            bannerChildren.append(
                HUDAXTextView(
                    identifier: HUDBannerAccessibilityID.bannerDetailNotice,
                    text: detail,
                    frame: NSRect(x: 10, y: 24, width: max(180, bannerRect.width - 20), height: 16)
                )
            )
        }

        var buttonX: CGFloat = 10
        for control in banner.controls {
            let actionID = HUDBannerAccessibilityID.actionIdentifier(for: control)
            let button = HUDAXButtonView(
                identifier: actionID,
                label: control.label,
                frame: NSRect(x: buttonX, y: 4, width: 176, height: 24),
                actionHandler: { [weak ownerPanel] in
                    _ = ownerPanel?.performBannerControl(control)
                }
            )
            bannerChildren.append(button)
            buttonX += 184
        }

        bannerGroup.replaceAXChildren(bannerChildren)
        axSupplementRoot.addSubview(bannerGroup)
    }
}

@MainActor
public final class SkydiveHUDPanel: NSPanel {
    /// Sits strictly one level above `SkydiveOverlayWindow` (`.statusBar`) so HUD chrome always orders above overlays.
    public static let hudWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    public static let defaultPanelSize = CGSize(width: 780, height: 156)
    public static let defaultScreenEdgeInsetPt: CGFloat = 16

    public private(set) var snapCorner: HUDSnapCorner
    public private(set) var theme: SkydiveTheme
    public private(set) var isComposerFocused: Bool = false
    public private(set) var keyYieldCount: Int = 0
    public let composerState = SkydiveHUDComposerState()

    public var ownSurfaceBox: OwnSurfaceBox?
    public var onQuartzFrameChanged: ((CGRect?) -> Void)?
    public var onOwnSurfaceChanged: ((OwnSurfaceSnapshot) -> Void)?
    public var onMinimised: (() -> Void)?
    public var onDidYieldTemporaryKeyFocus: (() -> Void)?
    public var onBannerControlRouted: ((InlineControlID) -> Void)?
    public var onSelectModelRequested: (() -> Void)?
    public var onSignInOrUpdateKeyRequested: (() -> Void)?

    private weak var attachedCoordinator: (any SessionCoordinating)?
    private weak var accessibleContentContainer: HUDPanelAccessibleContentView?
    private weak var previousInProcessKeyWindow: NSWindow?
    private var hasUnconsumedComposerFocusForKeyYield: Bool = false
    private var isHandlingMakeFirstResponder: Bool = false
    private var isYieldingTemporaryKeyFocus: Bool = false
    private var isSuppressingKeyYield: Bool = false
    private var isSuppressingOwnSurfacePublish: Bool = false

    public init(
        contentRect: NSRect = NSRect(origin: .zero, size: SkydiveHUDPanel.defaultPanelSize),
        snapCorner: HUDSnapCorner = .topCenter,
        theme: SkydiveTheme = .dark,
        ownSurfaceBox: OwnSurfaceBox? = nil
    ) {
        self.snapCorner = snapCorner
        self.theme = theme
        self.ownSurfaceBox = ownSurfaceBox

        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        FontLoader.registerBundledFonts()
        configurePanelBehavior()
        applyTheme(theme)
    }

    public convenience init(
        coordinator: any SessionCoordinating,
        contentRect: NSRect = NSRect(origin: .zero, size: SkydiveHUDPanel.defaultPanelSize),
        ownSurfaceBox: OwnSurfaceBox? = nil,
        onMinimised: (() -> Void)? = nil
    ) {
        let resolvedTheme = SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode)
        self.init(
            contentRect: contentRect,
            snapCorner: coordinator.hudSnapCorner,
            theme: resolvedTheme,
            ownSurfaceBox: ownSurfaceBox
        )
        self.onMinimised = onMinimised
        attach(coordinator: coordinator)
    }

    override public var canBecomeKey: Bool {
        true
    }

    override public var canBecomeMain: Bool {
        false
    }

    public var cgWindowID: UInt32? {
        windowNumber > 0 ? UInt32(windowNumber) : nil
    }

    /// Global top-left Quartz rect computed from `CGDisplayBounds(CGMainDisplayID()).height` via `QuartzScreenGeometry`.
    public var frameQuartzPt: CGRect {
        frameQuartzPt(primaryScreenHeightPt: Self.primaryDisplayHeightPt())
    }

    public func frameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect {
        QuartzScreenGeometry.quartzRect(
            fromAppKit: frame,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    /// Returns `frameQuartzPt` while visible, or `nil` when hidden/minimised so inactive rects do not intercept HID events.
    public var visibleFrameQuartzPt: CGRect? {
        isVisible ? frameQuartzPt : nil
    }

    public static func primaryDisplayHeightPt() -> CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    public static func primaryVisibleScreenFrameAppKit() -> CGRect {
        if let zeroOriginMenuBarScreen = NSScreen.screens.first {
            return zeroOriginMenuBarScreen.visibleFrame
        }
        let displayBounds = CGDisplayBounds(CGMainDisplayID())
        return CGRect(x: 0, y: 0, width: displayBounds.width, height: displayBounds.height)
    }

    public static func snappedAppKitFrame(
        panelSize: CGSize,
        corner: HUDSnapCorner,
        visibleScreenFrameAppKit: CGRect,
        edgeInsetPt: CGFloat = defaultScreenEdgeInsetPt
    ) -> CGRect {
        let y = visibleScreenFrameAppKit.maxY - panelSize.height - edgeInsetPt
        let x: CGFloat
        switch corner {
        case .topLeft:
            x = visibleScreenFrameAppKit.minX + edgeInsetPt
        case .topCenter:
            x = visibleScreenFrameAppKit.minX + floor((visibleScreenFrameAppKit.width - panelSize.width) / 2.0)
        case .topRight:
            x = visibleScreenFrameAppKit.maxX - panelSize.width - edgeInsetPt
        }
        return CGRect(x: x, y: y, width: panelSize.width, height: panelSize.height)
    }

    public static func snappedQuartzFrame(
        panelSize: CGSize,
        corner: HUDSnapCorner,
        visibleScreenFrameAppKit: CGRect,
        primaryScreenHeightPt: CGFloat = primaryDisplayHeightPt(),
        edgeInsetPt: CGFloat = defaultScreenEdgeInsetPt
    ) -> CGRect {
        let appKitRect = snappedAppKitFrame(
            panelSize: panelSize,
            corner: corner,
            visibleScreenFrameAppKit: visibleScreenFrameAppKit,
            edgeInsetPt: edgeInsetPt
        )
        return QuartzScreenGeometry.quartzRect(
            fromAppKit: appKitRect,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    public func attach(coordinator: any SessionCoordinating) {
        self.attachedCoordinator = coordinator
        self.snapCorner = coordinator.hudSnapCorner
        applyTheme(SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode))

        let rootView = SkydiveHUDView(
            coordinator: coordinator,
            composerState: composerState,
            onMinimise: { [weak self] in
                self?.minimiseHUD()
            },
            onComposerFocusChanged: { [weak self] focused in
                self?.updateComposerFocusState(focused)
            },
            onInspectorExpansionChanged: { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.sizeToFitContentPreservingTopAnchor()
                }
            }
        )

        let container = HUDPanelAccessibleContentView(
            frame: NSRect(origin: .zero, size: frame.size),
            rootView: rootView,
            coordinator: coordinator,
            ownerPanel: self
        )
        container.autoresizingMask = [.width, .height]
        self.contentView = container
        self.accessibleContentContainer = container
        publishOwnSurfaceGeometry()
    }

    public var activeBannerDescriptor: SessionStateBannerDescriptor? {
        guard let coordinator = attachedCoordinator else {
            return nil
        }
        return SessionStateBannerDescriptor.resolve(
            for: coordinator.sessionState,
            modality: coordinator.inputModality,
            quotaOrLimitNotice: coordinator.lastQuotaOrLimitNotice
        )
    }

    /// Executes an active §6.2 HUD banner action control non-modally (`0` modal loops, `0` attached sheets),
    /// routing through the attached `SessionCoordinating` store and invoking registered HUD callbacks.
    @discardableResult
    public func performBannerControl(_ control: InlineControlID) -> Bool {
        guard let coordinator = attachedCoordinator,
              let banner = activeBannerDescriptor,
              banner.controls.contains(control) else {
            return false
        }

        let hasSettingsTabHandler = (coordinator.onOpenSettingsTab != nil)
        let hasDedicatedSignInHandler = ((coordinator as? SessionUIStore)?.onOpenSignInOrUpdateKey != nil)

        coordinator.handleInlineControl(control)

        switch control {
        case .selectModel:
            if !hasSettingsTabHandler {
                onSelectModelRequested?()
            }
        case .signInOrUpdateKey:
            if !hasDedicatedSignInHandler {
                onSignInOrUpdateKeyRequested?()
            }
            if !hasSettingsTabHandler && onSignInOrUpdateKeyRequested == nil {
                onSelectModelRequested?()
            }
        default:
            break
        }

        accessibleContentContainer?.synchronizeAccessibilityHierarchy(force: true)
        onBannerControlRouted?(control)
        return true
    }

    public func sizeToFitContentPreservingTopAnchor(
        minHeightPt: CGFloat = 148,
        maxHeightPt: CGFloat = 560
    ) {
        let fittingHeight: CGFloat
        if let container = accessibleContentContainer {
            container.synchronizeAccessibilityHierarchy(force: false)
            fittingHeight = container.fittingContentHeight
        } else if let hostingView = contentView {
            hostingView.layoutSubtreeIfNeeded()
            fittingHeight = hostingView.fittingSize.height
        } else {
            return
        }
        guard fittingHeight > 0 else {
            return
        }
        let clampedHeight = min(max(ceil(fittingHeight), minHeightPt), maxHeightPt)
        guard abs(clampedHeight - frame.height) >= 1 else {
            return
        }
        let topEdgeAppKitY = frame.maxY
        let updatedFrame = NSRect(
            x: frame.origin.x,
            y: topEdgeAppKitY - clampedHeight,
            width: frame.width,
            height: clampedHeight
        )
        setFrame(updatedFrame, display: isVisible)
    }

    public func applyTheme(_ updatedTheme: SkydiveTheme) {
        self.theme = updatedTheme
        self.isOpaque = true
        self.backgroundColor = updatedTheme.surfacePrimary.nsColor
        self.appearance = NSAppearance(named: (updatedTheme.scheme == .light) ? .aqua : .darkAqua)
        self.animationBehavior = SkydiveTheme.isSystemReduceMotionEnabled ? .none : .utilityWindow
    }

    public func snap(
        to corner: HUDSnapCorner,
        visibleScreenFrameAppKit: CGRect? = nil,
        edgeInsetPt: CGFloat = defaultScreenEdgeInsetPt
    ) {
        self.snapCorner = corner
        let screenRect = visibleScreenFrameAppKit ?? Self.primaryVisibleScreenFrameAppKit()
        let targetFrame = Self.snappedAppKitFrame(
            panelSize: frame.size,
            corner: corner,
            visibleScreenFrameAppKit: screenRect,
            edgeInsetPt: edgeInsetPt
        )
        setFrame(targetFrame, display: isVisible)
    }

    public func showHUD(
        corner: HUDSnapCorner? = nil,
        visibleScreenFrameAppKit: CGRect? = nil
    ) {
        if let coordinator = attachedCoordinator {
            applyTheme(SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode))
        }
        snap(to: corner ?? snapCorner, visibleScreenFrameAppKit: visibleScreenFrameAppKit)
        orderFrontRegardless()
        publishOwnSurfaceGeometry()
    }

    public func minimiseHUD() {
        isSuppressingKeyYield = true
        hasUnconsumedComposerFocusForKeyYield = false
        if firstResponder is IMETextComposerTextView {
            _ = makeFirstResponder(nil)
        }
        isSuppressingKeyYield = false
        previousInProcessKeyWindow = nil
        updateComposerFocusState(false)
        orderOut(nil)
        publishOwnSurfaceGeometry()
        onMinimised?()
    }

    public func toggleHUDVisibility(visibleScreenFrameAppKit: CGRect? = nil) {
        if isVisible {
            minimiseHUD()
        } else {
            showHUD(visibleScreenFrameAppKit: visibleScreenFrameAppKit)
        }
    }

    public func currentOwnSurfaceSnapshot(
        primaryScreenHeightPt: CGFloat = primaryDisplayHeightPt()
    ) -> OwnSurfaceSnapshot {
        let hudRect = isVisible ? frameQuartzPt(primaryScreenHeightPt: primaryScreenHeightPt) : nil
        if let existing = ownSurfaceBox?.read() {
            return OwnSurfaceSnapshot(
                hudRectQuartzPt: hudRect,
                settingsRectQuartzPt: existing.settingsRectQuartzPt,
                onboardingRectQuartzPt: existing.onboardingRectQuartzPt,
                overlayDismissRectsQuartzPt: existing.overlayDismissRectsQuartzPt,
                isComposerFocused: isComposerFocused
            )
        }
        return OwnSurfaceSnapshot(
            hudRectQuartzPt: hudRect,
            isComposerFocused: isComposerFocused
        )
    }

    override public func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        publishOwnSurfaceGeometry()
    }

    override public func orderFront(_ sender: Any?) {
        super.orderFront(sender)
        publishOwnSurfaceGeometry()
    }

    override public func orderFrontRegardless() {
        super.orderFrontRegardless()
        publishOwnSurfaceGeometry()
    }

    override public func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        publishOwnSurfaceGeometry()
    }

    override public func close() {
        isSuppressingKeyYield = true
        hasUnconsumedComposerFocusForKeyYield = false
        previousInProcessKeyWindow = nil
        updateComposerFocusState(false)
        super.close()
        isSuppressingKeyYield = false
        publishOwnSurfaceGeometry()
    }

    override public func makeKey() {
        capturePreviousInProcessKeyWindowIfNeeded()
        super.makeKey()
    }

    override public func makeKeyAndOrderFront(_ sender: Any?) {
        capturePreviousInProcessKeyWindowIfNeeded()
        super.makeKeyAndOrderFront(sender)
        publishOwnSurfaceGeometry()
    }

    override public func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if responder is IMETextComposerTextView {
            capturePreviousInProcessKeyWindowIfNeeded()
        }
        let wasComposerFocused = (firstResponder is IMETextComposerTextView) || isComposerFocused
        let shouldYieldAfterResign = wasComposerFocused
            && hasUnconsumedComposerFocusForKeyYield
            && (responder == nil)
            && !isSuppressingKeyYield

        isHandlingMakeFirstResponder = true
        let changed = super.makeFirstResponder(responder)
        isHandlingMakeFirstResponder = false

        let focusedNow = (firstResponder is IMETextComposerTextView)
        let didFocusChange = (wasComposerFocused != focusedNow)
        isComposerFocused = focusedNow

        if focusedNow {
            hasUnconsumedComposerFocusForKeyYield = true
            if didFocusChange {
                publishOwnSurfaceGeometry()
            }
        } else {
            hasUnconsumedComposerFocusForKeyYield = false
            if shouldYieldAfterResign {
                yieldTemporaryKeyFocus()
            } else if didFocusChange {
                publishOwnSurfaceGeometry()
            }
        }
        return changed
    }

    /// Relinquishes temporary `.nonactivatingPanel` key-window focus after composer Return submit (or Escape cancel)
    /// while keeping `SkydiveHUDPanel` visible at `.statusBar + 1` and restoring key focus to the active target window.
    public func yieldTemporaryKeyFocus() {
        guard !isYieldingTemporaryKeyFocus else {
            return
        }
        isYieldingTemporaryKeyFocus = true
        defer {
            isYieldingTemporaryKeyFocus = false
        }

        hasUnconsumedComposerFocusForKeyYield = false
        if firstResponder is IMETextComposerTextView {
            isSuppressingKeyYield = true
            _ = super.makeFirstResponder(nil)
            isSuppressingKeyYield = false
        }
        isComposerFocused = false

        let wasVisible = isVisible
        let wasKey = isKeyWindow
        let savedInProcessKeyWindow = previousInProcessKeyWindow
        previousInProcessKeyWindow = nil

        if wasKey {
            if NSApp?.isActive == true,
               let target = savedInProcessKeyWindow,
               target !== self,
               target.isVisible,
               !target.isMiniaturized,
               target.canBecomeKey {
                target.makeKey()
            }

            if isKeyWindow {
                isSuppressingOwnSurfacePublish = true
                if wasVisible {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    super.orderOut(nil)
                    super.orderFrontRegardless()
                    CATransaction.commit()
                } else {
                    super.orderOut(nil)
                }
                isSuppressingOwnSurfacePublish = false

                if let target = savedInProcessKeyWindow,
                   target !== self,
                   target.isVisible,
                   !target.isMiniaturized,
                   target.canBecomeKey,
                   !target.isKeyWindow {
                    target.makeKey()
                }
            }
        }

        keyYieldCount += 1
        publishOwnSurfaceGeometry()
        onDidYieldTemporaryKeyFocus?()
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) {
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "d",
           let coordinator = attachedCoordinator {
            coordinator.toggleInputModality()
            return true
        }
        return false
    }

    private func configurePanelBehavior() {
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = Self.hudWindowLevel
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        hasShadow = true
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    }

    private func capturePreviousInProcessKeyWindowIfNeeded() {
        guard let currentKey = NSApp?.keyWindow,
              currentKey !== self,
              !(currentKey is SkydiveOverlayWindow),
              !(currentKey is SkydiveOverlayDismissPanel),
              currentKey.canBecomeKey else {
            return
        }
        previousInProcessKeyWindow = currentKey
    }

    private func updateComposerFocusState(_ focused: Bool) {
        if isHandlingMakeFirstResponder || isYieldingTemporaryKeyFocus {
            isComposerFocused = focused
            if focused {
                hasUnconsumedComposerFocusForKeyYield = true
            }
            return
        }
        guard isComposerFocused != focused else {
            return
        }
        let wasFocused = isComposerFocused
        let shouldYield = wasFocused
            && !focused
            && hasUnconsumedComposerFocusForKeyYield
            && !isSuppressingKeyYield
            && isKeyWindow
        isComposerFocused = focused
        hasUnconsumedComposerFocusForKeyYield = focused

        if shouldYield {
            yieldTemporaryKeyFocus()
        } else {
            publishOwnSurfaceGeometry()
        }
    }

    public func publishOwnSurfaceGeometry(
        primaryScreenHeightPt: CGFloat = primaryDisplayHeightPt()
    ) {
        guard !isSuppressingOwnSurfacePublish else {
            return
        }
        let visibleQuartzRect = isVisible ? frameQuartzPt(primaryScreenHeightPt: primaryScreenHeightPt) : nil
        let focused = isComposerFocused

        let snapshot: OwnSurfaceSnapshot
        if let ownSurfaceBox {
            ownSurfaceBox.update { current in
                current.hudRectQuartzPt = visibleQuartzRect
                current.isComposerFocused = focused
            }
            snapshot = ownSurfaceBox.read()
        } else {
            snapshot = OwnSurfaceSnapshot(
                hudRectQuartzPt: visibleQuartzRect,
                isComposerFocused: focused
            )
        }

        onQuartzFrameChanged?(visibleQuartzRect)
        onOwnSurfaceChanged?(snapshot)
    }
}
