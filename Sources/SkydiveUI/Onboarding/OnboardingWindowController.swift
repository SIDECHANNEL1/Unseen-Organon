import AppKit
import CoreGraphics
import SkydiveCore
import SwiftUI

@MainActor
private final class OnboardingHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func accessibilityChildren() -> [Any]? {
        []
    }
}

@MainActor
private final class OnboardingAXGroupView: NSView {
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
private final class OnboardingAXTextView: NSView {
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

    override var acceptsFirstResponder: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {}
}

@MainActor
private final class OnboardingAXButtonView: NSButton {
    private let actionHandler: () -> Void

    init(
        identifier: String,
        label: String,
        isEnabledFlag: Bool = true,
        frame: NSRect,
        actionHandler: @escaping () -> Void
    ) {
        self.actionHandler = actionHandler
        super.init(frame: frame)
        self.title = label
        self.isBordered = false
        self.isEnabled = isEnabledFlag
        self.refusesFirstResponder = true
        self.target = self
        self.action = #selector(invokeButtonAction)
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
    private func invokeButtonAction() {
        guard isEnabled else {
            return
        }
        actionHandler()
    }
}

@MainActor
private final class OnboardingAccessibleContentView: NSView {
    private let hostingView: OnboardingHostingView<SystemReadinessChecklistView>
    private let axRootGroup: OnboardingAXGroupView
    private weak var coordinator: (any SessionCoordinating)?
    private let viewState: OnboardingChecklistViewState
    private let onDidStartWithTextOnly: () -> Void
    private var lastSyncedDescriptor: SystemReadinessChecklistDescriptor?
    private var lastSyncedExpandedItems: Set<OnboardingChecklistItemID> = []
    private var lastSyncedSize: CGSize = .zero

    init(
        frame: NSRect,
        rootView: SystemReadinessChecklistView,
        coordinator: any SessionCoordinating,
        viewState: OnboardingChecklistViewState,
        onDidStartWithTextOnly: @escaping () -> Void
    ) {
        self.hostingView = OnboardingHostingView(rootView: rootView)
        self.axRootGroup = OnboardingAXGroupView(
            identifier: OnboardingAccessibilityID.root,
            role: .group,
            label: SystemReadinessChecklistDescriptor.titleText,
            frame: NSRect(origin: .zero, size: frame.size)
        )
        self.coordinator = coordinator
        self.viewState = viewState
        self.onDidStartWithTextOnly = onDidStartWithTextOnly

        super.init(frame: frame)
        self.setAccessibilityElement(false)

        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)

        axRootGroup.frame = bounds
        axRootGroup.autoresizingMask = [.width, .height]
        addSubview(axRootGroup)

        synchronizeAccessibilityHierarchy(force: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
        axRootGroup.frame = bounds
        synchronizeAccessibilityHierarchy(force: bounds.size != lastSyncedSize)
    }

    override func accessibilityChildren() -> [Any]? {
        synchronizeAccessibilityHierarchy(force: false)
        return [axRootGroup]
    }

    func synchronizeAccessibilityHierarchy(force: Bool) {
        guard let coordinator else {
            return
        }
        let descriptor = SystemReadinessChecklistDescriptor.resolve(from: coordinator)
        let expandedSnapshot = viewState.expandedItemIDs
        let currentSize = CGSize(
            width: max(bounds.width, 560),
            height: max(bounds.height, 520)
        )
        if !force,
           descriptor == lastSyncedDescriptor,
           expandedSnapshot == lastSyncedExpandedItems,
           currentSize == lastSyncedSize,
           !axRootGroup.subviews.isEmpty {
            return
        }

        lastSyncedDescriptor = descriptor
        lastSyncedExpandedItems = expandedSnapshot
        lastSyncedSize = currentSize

        let insetX: CGFloat = 16
        let contentWidth = max(320, currentSize.width - (insetX * 2))
        let footerRect = NSRect(x: insetX, y: 16, width: contentWidth, height: 44)
        let headerHeight: CGFloat = 64
        let headerRect = NSRect(
            x: insetX,
            y: currentSize.height - 16 - headerHeight,
            width: contentWidth,
            height: headerHeight
        )

        var checklistTopY = headerRect.minY - 10
        var bannerGroupView: OnboardingAXGroupView?

        if let banner = descriptor.inlineBanner {
            let bannerHeight: CGFloat = 64
            let bannerRect = NSRect(
                x: insetX,
                y: checklistTopY - bannerHeight,
                width: contentWidth,
                height: bannerHeight
            )
            checklistTopY = bannerRect.minY - 10
            bannerGroupView = buildBannerAXGroup(
                banner: banner,
                frame: bannerRect,
                coordinator: coordinator
            )
        }

        let checklistBottomY = footerRect.maxY + 10
        let checklistHeight = max(180, checklistTopY - checklistBottomY)
        let checklistRect = NSRect(
            x: insetX,
            y: checklistBottomY,
            width: contentWidth,
            height: checklistHeight
        )

        let headerGroup = buildHeaderAXGroup(
            descriptor: descriptor,
            frame: headerRect,
            coordinator: coordinator
        )
        let checklistGroup = buildChecklistAXGroup(
            descriptor: descriptor,
            frame: checklistRect,
            coordinator: coordinator
        )
        let footerGroup = buildFooterAXGroup(
            descriptor: descriptor,
            frame: footerRect,
            coordinator: coordinator
        )

        var rootChildren: [NSView] = [headerGroup]
        if let bannerGroupView {
            rootChildren.append(bannerGroupView)
        }
        rootChildren.append(checklistGroup)
        rootChildren.append(footerGroup)

        axRootGroup.frame = NSRect(origin: .zero, size: currentSize)
        axRootGroup.replaceAXChildren(rootChildren)
    }

    private func buildHeaderAXGroup(
        descriptor: SystemReadinessChecklistDescriptor,
        frame: NSRect,
        coordinator: any SessionCoordinating
    ) -> OnboardingAXGroupView {
        let group = OnboardingAXGroupView(
            identifier: OnboardingAccessibilityID.header,
            role: .group,
            label: descriptor.headerTitle,
            frame: frame
        )
        let width = frame.width
        let titleNode = OnboardingAXTextView(
            identifier: OnboardingAccessibilityID.headerTitle,
            text: descriptor.headerTitle,
            frame: NSRect(x: 0, y: 32, width: max(180, width - 320), height: 24)
        )
        let badgeNode = OnboardingAXTextView(
            identifier: OnboardingAccessibilityID.headerReadinessBadge,
            text: descriptor.headerReadinessBadgeLabel,
            frame: NSRect(x: max(184, width - 312), y: 32, width: 152, height: 24)
        )
        let recheckButton = OnboardingAXButtonView(
            identifier: OnboardingAccessibilityID.recheckReadinessButton,
            label: descriptor.recheckReadinessLabel,
            frame: NSRect(x: max(340, width - 152), y: 32, width: 152, height: 26),
            actionHandler: { [weak coordinator] in
                coordinator?.refreshSystemReadiness()
            }
        )
        let subtitleNode = OnboardingAXTextView(
            identifier: OnboardingAccessibilityID.headerSubtitle,
            text: descriptor.headerSubtitle,
            frame: NSRect(x: 0, y: 2, width: width, height: 24)
        )
        group.replaceAXChildren([titleNode, badgeNode, recheckButton, subtitleNode])
        return group
    }

    private func buildBannerAXGroup(
        banner: SessionStateBannerDescriptor,
        frame: NSRect,
        coordinator: any SessionCoordinating
    ) -> OnboardingAXGroupView {
        let group = OnboardingAXGroupView(
            identifier: "hud.stateBanner",
            role: .group,
            label: banner.title,
            frame: frame
        )
        var children: [NSView] = [
            OnboardingAXTextView(
                identifier: "banner.title",
                text: banner.title,
                frame: NSRect(x: 8, y: 34, width: max(160, frame.width - 16), height: 22)
            )
        ]

        if let detail = banner.detailNotice {
            children.append(
                OnboardingAXTextView(
                    identifier: "banner.detailNotice",
                    text: detail,
                    frame: NSRect(x: 8, y: 20, width: max(160, frame.width - 16), height: 16)
                )
            )
        }

        var buttonX: CGFloat = 8
        for (index, control) in banner.controls.enumerated() {
            let button = OnboardingAXButtonView(
                identifier: "hud.stateBanner.control.\(index)",
                label: control.label,
                frame: NSRect(x: buttonX, y: 4, width: 148, height: 24),
                actionHandler: { [weak coordinator] in
                    coordinator?.handleInlineControl(control)
                }
            )
            children.append(button)
            buttonX += 156
        }

        group.replaceAXChildren(children)
        return group
    }

    private func buildChecklistAXGroup(
        descriptor: SystemReadinessChecklistDescriptor,
        frame: NSRect,
        coordinator: any SessionCoordinating
    ) -> OnboardingAXGroupView {
        let checklistGroup = OnboardingAXGroupView(
            identifier: OnboardingAccessibilityID.checklist,
            role: .scrollArea,
            label: "Checklist Items",
            frame: frame
        )

        let count = max(1, descriptor.items.count)
        let spacing: CGFloat = 8
        let cardHeight = max(72, floor((frame.height - CGFloat(count - 1) * spacing) / CGFloat(count)))

        var cardViews: [NSView] = []
        cardViews.reserveCapacity(descriptor.items.count)

        for (index, item) in descriptor.items.enumerated() {
            let topOffset = CGFloat(index) * (cardHeight + spacing)
            let cardY = max(0, frame.height - topOffset - cardHeight)
            let cardRect = NSRect(x: 0, y: cardY, width: frame.width, height: cardHeight)
            cardViews.append(
                buildChecklistCardAXGroup(
                    item: item,
                    selectedSpeechLocale: descriptor.selectedSpeechLocale,
                    frame: cardRect,
                    coordinator: coordinator
                )
            )
        }

        checklistGroup.replaceAXChildren(cardViews)
        return checklistGroup
    }

    private func buildChecklistCardAXGroup(
        item: OnboardingChecklistItemDescriptor,
        selectedSpeechLocale: String,
        frame: NSRect,
        coordinator: any SessionCoordinating
    ) -> OnboardingAXGroupView {
        let isExpanded = viewState.isExpanded(item.id)
        let cardGroup = OnboardingAXGroupView(
            identifier: item.cardAccessibilityIdentifier,
            role: .group,
            label: item.cardAccessibilityLabel,
            frame: frame
        )
        let width = frame.width
        let topY = max(44, frame.height - 28)

        let titleNode = OnboardingAXTextView(
            identifier: item.titleAccessibilityIdentifier,
            text: item.title,
            frame: NSRect(x: 10, y: topY, width: max(160, (width * 0.5) - 16), height: 20)
        )
        let badgeNode = OnboardingAXTextView(
            identifier: item.badgeAccessibilityIdentifier,
            text: item.badge.label,
            frame: NSRect(x: max(172, width * 0.5), y: topY, width: max(140, (width * 0.5) - 10), height: 20)
        )
        let guidanceNode = OnboardingAXTextView(
            identifier: item.guidanceAccessibilityIdentifier,
            text: item.visibleGuidanceText(isExpanded: isExpanded),
            frame: NSRect(x: 10, y: 32, width: max(180, width - 124), height: max(20, topY - 34))
        )

        let itemID = item.id
        let detailsButton = OnboardingAXButtonView(
            identifier: item.detailsButtonAccessibilityIdentifier,
            label: OnboardingChecklistItemDescriptor.detailsToggleLabel(isExpanded: isExpanded),
            frame: NSRect(x: max(196, width - 106), y: 32, width: 96, height: 22),
            actionHandler: { [weak self] in
                guard let self else { return }
                self.viewState.toggleDetails(for: itemID)
                self.synchronizeAccessibilityHierarchy(force: true)
            }
        )

        var children: [NSView] = [titleNode, badgeNode, guidanceNode, detailsButton]

        if isExpanded {
            children.append(
                OnboardingAXTextView(
                    identifier: item.detailNoteAccessibilityIdentifier,
                    text: item.detailNote,
                    frame: NSRect(x: 10, y: 20, width: max(200, width - 20), height: 18)
                )
            )
        }

        if item.showsGrantMicrophoneAccessButton, let grantLabel = item.grantMicrophoneAccessLabel {
            children.append(
                OnboardingAXButtonView(
                    identifier: OnboardingAccessibilityID.grantMicrophoneAccessButton,
                    label: grantLabel,
                    frame: NSRect(x: 10, y: 6, width: 176, height: 24),
                    actionHandler: { [weak self, weak coordinator] in
                        Task { @MainActor in
                            _ = await coordinator?.requestMicrophonePermissionIfNotDetermined()
                            self?.synchronizeAccessibilityHierarchy(force: true)
                        }
                    }
                )
            )
        }

        if item.showsSpeechPackControls(isExpanded: isExpanded) {
            var localeX: CGFloat = 96
            for localeStatus in item.speechLocaleStatuses {
                let localeID = localeStatus.localeIdentifier
                let localeButton = OnboardingAXButtonView(
                    identifier: localeStatus.accessibilityIdentifier,
                    label: localeStatus.chipLabel,
                    frame: NSRect(x: localeX, y: 28, width: 148, height: 22),
                    actionHandler: { [weak self, weak coordinator] in
                        coordinator?.setSelectedSpeechLocale(localeID)
                        self?.synchronizeAccessibilityHierarchy(force: true)
                    }
                )
                children.append(localeButton)
                localeX += 156

                if let progressLabel = localeStatus.installProgressLabel {
                    children.append(
                        OnboardingAXTextView(
                            identifier: localeStatus.installProgressAccessibilityIdentifier,
                            text: progressLabel,
                            frame: NSRect(x: 10, y: 18, width: max(200, width - 20), height: 16)
                        )
                    )
                }
            }

            if let installLabel = item.installSpeechPackLabel {
                let isInstalling = item.isSelectedSpeechPackInstalling
                let installButton = OnboardingAXButtonView(
                    identifier: OnboardingAccessibilityID.installSpeechPackButton,
                    label: installLabel,
                    isEnabledFlag: !isInstalling,
                    frame: NSRect(x: 194, y: 6, width: 172, height: 24),
                    actionHandler: { [weak self, weak coordinator] in
                        guard !isInstalling else { return }
                        coordinator?.requestSpeechPackInstall(locale: selectedSpeechLocale)
                        self?.synchronizeAccessibilityHierarchy(force: true)
                    }
                )
                children.append(installButton)
            }
        }

        if item.showsOpenSettingsButton(isExpanded: isExpanded) {
            let target = item.settingsTarget
            let openSettingsX: CGFloat = item.showsGrantMicrophoneAccessButton ? 194 : 10
            let openSettingsButton = OnboardingAXButtonView(
                identifier: item.openSettingsAccessibilityIdentifier,
                label: item.openSettingsLabel,
                frame: NSRect(x: openSettingsX, y: 6, width: 176, height: 24),
                actionHandler: { [weak coordinator] in
                    coordinator?.openPrivacyOrSystemSettings(for: target)
                }
            )
            children.append(openSettingsButton)
        }

        cardGroup.replaceAXChildren(children)
        return cardGroup
    }

    private func buildFooterAXGroup(
        descriptor: SystemReadinessChecklistDescriptor,
        frame: NSRect,
        coordinator: any SessionCoordinating
    ) -> OnboardingAXGroupView {
        let footerGroup = OnboardingAXGroupView(
            identifier: OnboardingAccessibilityID.footer,
            role: .group,
            label: "Onboarding Footer",
            frame: frame
        )
        let buttonWidth: CGFloat = 196
        let noteNode = OnboardingAXTextView(
            identifier: OnboardingAccessibilityID.footerDefaultModelNote,
            text: descriptor.footerDefaultModelNote,
            frame: NSRect(x: 0, y: 8, width: max(180, frame.width - buttonWidth - 12), height: 28)
        )
        let startCallback = onDidStartWithTextOnly
        let startButton = OnboardingAXButtonView(
            identifier: OnboardingAccessibilityID.startWithTextOnlyButton,
            label: descriptor.startWithTextOnlyLabel,
            isEnabledFlag: descriptor.isStartWithTextOnlyEnabled,
            frame: NSRect(x: max(188, frame.width - buttonWidth), y: 6, width: buttonWidth, height: 32),
            actionHandler: { [weak coordinator] in
                coordinator?.startWithTextOnly()
                startCallback()
            }
        )
        footerGroup.replaceAXChildren([noteNode, startButton])
        return footerGroup
    }
}

@MainActor
public final class OnboardingWindow: NSWindow {
    public static let defaultWindowSize = CGSize(width: 660, height: 680)
    public static let defaultWindowTitle = "Skydive \u{2014} System Readiness"

    public private(set) var theme: SkydiveTheme
    public var primaryDisplayHeightProvider: @Sendable () -> CGFloat
    fileprivate var onGeometryOrVisibilityChanged: (() -> Void)?
    fileprivate weak var keyEquivalentCoordinator: (any SessionCoordinating)?

    public init(
        contentRect: NSRect = NSRect(origin: .zero, size: OnboardingWindow.defaultWindowSize),
        theme: SkydiveTheme = .dark,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            CGDisplayBounds(CGMainDisplayID()).height
        }
    ) {
        self.theme = theme
        self.primaryDisplayHeightProvider = primaryDisplayHeightProvider

        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        FontLoader.registerBundledFonts()
        configureNonModalWindowBehavior()
        applyTheme(theme)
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

    /// Global top-left Quartz rect computed from `CGDisplayBounds(CGMainDisplayID()).height` via `QuartzScreenGeometry`.
    public var frameQuartzPt: CGRect {
        frameQuartzPt(primaryScreenHeightPt: primaryDisplayHeightProvider())
    }

    public func frameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect {
        QuartzScreenGeometry.quartzRect(
            fromAppKit: frame,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    /// Returns `frameQuartzPt` while visible and non-miniaturised, or `nil` when hidden/closed/miniaturised so inactive rects never intercept HID events.
    public var visibleFrameQuartzPt: CGRect? {
        (isVisible && !isMiniaturized) ? frameQuartzPt : nil
    }

    public func visibleFrameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect? {
        (isVisible && !isMiniaturized) ? frameQuartzPt(primaryScreenHeightPt: primaryScreenHeightPt) : nil
    }

    public func applyTheme(_ updatedTheme: SkydiveTheme) {
        self.theme = updatedTheme
        self.isOpaque = true
        self.backgroundColor = updatedTheme.surfacePrimary.nsColor
        self.appearance = NSAppearance(named: (updatedTheme.scheme == .light) ? .aqua : .darkAqua)
        self.animationBehavior = SkydiveTheme.isSystemReduceMotionEnabled ? .none : .documentWindow
    }

    override public func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        onGeometryOrVisibilityChanged?()
    }

    override public func orderFront(_ sender: Any?) {
        super.orderFront(sender)
        onGeometryOrVisibilityChanged?()
    }

    override public func orderFrontRegardless() {
        super.orderFrontRegardless()
        onGeometryOrVisibilityChanged?()
    }

    override public func makeKeyAndOrderFront(_ sender: Any?) {
        super.makeKeyAndOrderFront(sender)
        onGeometryOrVisibilityChanged?()
    }

    override public func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        onGeometryOrVisibilityChanged?()
    }

    override public func miniaturize(_ sender: Any?) {
        super.miniaturize(sender)
        onGeometryOrVisibilityChanged?()
    }

    override public func deminiaturize(_ sender: Any?) {
        super.deminiaturize(sender)
        onGeometryOrVisibilityChanged?()
    }

    override public func close() {
        super.close()
        onGeometryOrVisibilityChanged?()
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) {
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "d",
           let coordinator = keyEquivalentCoordinator {
            coordinator.toggleInputModality()
            return true
        }
        return false
    }

    private func configureNonModalWindowBehavior() {
        title = Self.defaultWindowTitle
        identifier = NSUserInterfaceItemIdentifier(OnboardingAccessibilityID.window)
        isReleasedWhenClosed = false
        level = .normal
        hidesOnDeactivate = false
        hasShadow = true
        preventsApplicationTerminationWhenModal = false
        minSize = NSSize(width: 560, height: 500)
    }
}

@MainActor
public final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    public static let defaultWindowSize = OnboardingWindow.defaultWindowSize

    public let onboardingWindow: OnboardingWindow
    public let viewState = OnboardingChecklistViewState()
    public var ownSurfaceBox: OwnSurfaceBox?
    public var onQuartzFrameChanged: ((CGRect?) -> Void)?
    public var onOwnSurfaceChanged: ((OwnSurfaceSnapshot) -> Void)?
    public var onDidStartWithTextOnly: (() -> Void)?
    public var dismissesOnStartWithTextOnly: Bool = true

    private weak var attachedCoordinator: (any SessionCoordinating)?
    private var hasPositionedInitialFrame: Bool

    public init(
        contentRect: NSRect = NSRect(origin: .zero, size: OnboardingWindowController.defaultWindowSize),
        theme: SkydiveTheme = .dark,
        ownSurfaceBox: OwnSurfaceBox? = nil,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            CGDisplayBounds(CGMainDisplayID()).height
        }
    ) {
        let createdWindow = OnboardingWindow(
            contentRect: contentRect,
            theme: theme,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider
        )
        self.onboardingWindow = createdWindow
        self.ownSurfaceBox = ownSurfaceBox
        self.hasPositionedInitialFrame = (contentRect.origin != .zero)

        super.init(window: createdWindow)

        createdWindow.delegate = self
        createdWindow.onGeometryOrVisibilityChanged = { [weak self] in
            self?.publishOwnSurfaceGeometry()
        }
    }

    public convenience init(
        coordinator: any SessionCoordinating,
        contentRect: NSRect = NSRect(origin: .zero, size: OnboardingWindowController.defaultWindowSize),
        theme: SkydiveTheme? = nil,
        ownSurfaceBox: OwnSurfaceBox? = nil,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            CGDisplayBounds(CGMainDisplayID()).height
        },
        onDidStartWithTextOnly: (() -> Void)? = nil
    ) {
        let resolvedTheme = theme ?? SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode)
        self.init(
            contentRect: contentRect,
            theme: resolvedTheme,
            ownSurfaceBox: ownSurfaceBox,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider
        )
        self.onDidStartWithTextOnly = onDidStartWithTextOnly
        attach(coordinator: coordinator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public var theme: SkydiveTheme {
        onboardingWindow.theme
    }

    public var primaryDisplayHeightProvider: @Sendable () -> CGFloat {
        get { onboardingWindow.primaryDisplayHeightProvider }
        set {
            onboardingWindow.primaryDisplayHeightProvider = newValue
            publishOwnSurfaceGeometry()
        }
    }

    public var isWindowVisible: Bool {
        onboardingWindow.isVisible
    }

    public var frameQuartzPt: CGRect {
        onboardingWindow.frameQuartzPt
    }

    public func frameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect {
        onboardingWindow.frameQuartzPt(primaryScreenHeightPt: primaryScreenHeightPt)
    }

    public var visibleFrameQuartzPt: CGRect? {
        onboardingWindow.visibleFrameQuartzPt
    }

    public static func primaryDisplayHeightPt() -> CGFloat {
        OnboardingWindow.primaryDisplayHeightPt()
    }

    public static func primaryVisibleScreenFrameAppKit() -> CGRect {
        OnboardingWindow.primaryVisibleScreenFrameAppKit()
    }

    public static func centeredAppKitFrame(
        windowSize: CGSize,
        visibleScreenFrameAppKit: CGRect
    ) -> CGRect {
        let x = visibleScreenFrameAppKit.minX + floor((visibleScreenFrameAppKit.width - windowSize.width) / 2.0)
        let y = visibleScreenFrameAppKit.minY + floor((visibleScreenFrameAppKit.height - windowSize.height) / 2.0)
        return CGRect(x: x, y: y, width: windowSize.width, height: windowSize.height)
    }

    public static func centeredQuartzFrame(
        windowSize: CGSize,
        visibleScreenFrameAppKit: CGRect,
        primaryScreenHeightPt: CGFloat = primaryDisplayHeightPt()
    ) -> CGRect {
        let appKitRect = centeredAppKitFrame(
            windowSize: windowSize,
            visibleScreenFrameAppKit: visibleScreenFrameAppKit
        )
        return QuartzScreenGeometry.quartzRect(
            fromAppKit: appKitRect,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    public func attach(coordinator: any SessionCoordinating) {
        self.attachedCoordinator = coordinator
        onboardingWindow.keyEquivalentCoordinator = coordinator
        applyTheme(SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode))

        let checklistView = SystemReadinessChecklistView(
            coordinator: coordinator,
            viewState: viewState,
            onDidStartWithTextOnly: { [weak self] in
                self?.handleStartWithTextOnlyTriggered()
            }
        )

        let contentContainer = OnboardingAccessibleContentView(
            frame: NSRect(origin: .zero, size: onboardingWindow.frame.size),
            rootView: checklistView,
            coordinator: coordinator,
            viewState: viewState,
            onDidStartWithTextOnly: { [weak self] in
                self?.handleStartWithTextOnlyTriggered()
            }
        )
        contentContainer.autoresizingMask = [.width, .height]
        onboardingWindow.contentView = contentContainer
        publishOwnSurfaceGeometry()
    }

    public func applyTheme(_ updatedTheme: SkydiveTheme) {
        onboardingWindow.applyTheme(updatedTheme)
    }

    public func centerOnPrimaryDisplay(visibleScreenFrameAppKit: CGRect? = nil) {
        let screenRect = visibleScreenFrameAppKit ?? Self.primaryVisibleScreenFrameAppKit()
        let targetFrame = Self.centeredAppKitFrame(
            windowSize: onboardingWindow.frame.size,
            visibleScreenFrameAppKit: screenRect
        )
        hasPositionedInitialFrame = true
        onboardingWindow.setFrame(targetFrame, display: onboardingWindow.isVisible)
    }

    /// Presents the non-modal System Readiness Onboarding window without blocking HUD, Settings, or other apps.
    public func showOnboarding(
        visibleScreenFrameAppKit: CGRect? = nil,
        makeKey: Bool = false,
        refreshReadiness: Bool = false
    ) {
        if let coordinator = attachedCoordinator {
            applyTheme(SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode))
            if refreshReadiness {
                coordinator.refreshSystemReadiness()
            }
        }

        if let visibleScreenFrameAppKit {
            centerOnPrimaryDisplay(visibleScreenFrameAppKit: visibleScreenFrameAppKit)
        } else if !hasPositionedInitialFrame {
            centerOnPrimaryDisplay()
        }

        if makeKey {
            onboardingWindow.makeKeyAndOrderFront(nil)
        } else {
            onboardingWindow.orderFrontRegardless()
        }

        onboardingWindow.contentView?.layoutSubtreeIfNeeded()
        publishOwnSurfaceGeometry()
    }

    public func dismissOnboarding() {
        onboardingWindow.orderOut(nil)
        publishOwnSurfaceGeometry(forceHidden: true)
    }

    override public func close() {
        super.close()
        publishOwnSurfaceGeometry(forceHidden: true)
    }

    public func currentOwnSurfaceSnapshot(
        primaryScreenHeightPt: CGFloat? = nil
    ) -> OwnSurfaceSnapshot {
        let resolvedHeight = primaryScreenHeightPt ?? onboardingWindow.primaryDisplayHeightProvider()
        let onboardingRect = onboardingWindow.visibleFrameQuartzPt(primaryScreenHeightPt: resolvedHeight)

        if let existing = ownSurfaceBox?.read() {
            return OwnSurfaceSnapshot(
                hudRectQuartzPt: existing.hudRectQuartzPt,
                settingsRectQuartzPt: existing.settingsRectQuartzPt,
                onboardingRectQuartzPt: onboardingRect,
                overlayDismissRectsQuartzPt: existing.overlayDismissRectsQuartzPt,
                isComposerFocused: existing.isComposerFocused
            )
        }

        return OwnSurfaceSnapshot(
            onboardingRectQuartzPt: onboardingRect
        )
    }

    @discardableResult
    public func publishOwnSurfaceGeometry(
        primaryScreenHeightPt: CGFloat? = nil,
        forceHidden: Bool = false
    ) -> OwnSurfaceSnapshot {
        let resolvedHeight = primaryScreenHeightPt ?? onboardingWindow.primaryDisplayHeightProvider()
        let visibleQuartzRect: CGRect?
        if !forceHidden {
            visibleQuartzRect = onboardingWindow.visibleFrameQuartzPt(primaryScreenHeightPt: resolvedHeight)
        } else {
            visibleQuartzRect = nil
        }

        let snapshot: OwnSurfaceSnapshot
        if let ownSurfaceBox {
            ownSurfaceBox.update { current in
                current.onboardingRectQuartzPt = visibleQuartzRect
            }
            snapshot = ownSurfaceBox.read()
        } else {
            snapshot = OwnSurfaceSnapshot(
                onboardingRectQuartzPt: visibleQuartzRect
            )
        }

        onQuartzFrameChanged?(visibleQuartzRect)
        onOwnSurfaceChanged?(snapshot)
        return snapshot
    }

    // MARK: - NSWindowDelegate

    public func windowDidMove(_ notification: Notification) {
        publishOwnSurfaceGeometry()
    }

    public func windowDidResize(_ notification: Notification) {
        publishOwnSurfaceGeometry()
    }

    public func windowDidChangeScreen(_ notification: Notification) {
        publishOwnSurfaceGeometry()
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        publishOwnSurfaceGeometry()
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        publishOwnSurfaceGeometry()
    }

    public func windowWillClose(_ notification: Notification) {
        publishOwnSurfaceGeometry(forceHidden: true)
    }

    // MARK: - Private Helpers

    private func handleStartWithTextOnlyTriggered() {
        if dismissesOnStartWithTextOnly {
            dismissOnboarding()
        }
        onDidStartWithTextOnly?()
    }
}
