import AppKit
import CoreGraphics
import Foundation
import Observation
import SkydiveCore
import SkydiveOrchestrator
import SwiftUI

// MARK: - Observation-Backed Settings State (Zero SwiftUI Property-Wrapper Macros)

@MainActor
@Observable
public final class SkydiveSettingsViewState {
    public var selectedTab: SettingsTabID
    @ObservationIgnored
    public let modelPickerDraftState: ModelPickerDraftState
    @ObservationIgnored
    public let customInstructionsDraftState: CustomInstructionsDraftState
    @ObservationIgnored
    public let cliSignInDrawerState: CLISignInDrawerState

    public init(
        selectedTab: SettingsTabID = .permissionsAndReadiness,
        modelPickerDraftState: ModelPickerDraftState = ModelPickerDraftState(),
        customInstructionsDraftState: CustomInstructionsDraftState = CustomInstructionsDraftState(),
        cliAuthController: (any CLIRuntimeAuthControlling)? = nil,
        cliSignInDrawerState: CLISignInDrawerState? = nil
    ) {
        self.selectedTab = selectedTab
        self.modelPickerDraftState = modelPickerDraftState
        self.customInstructionsDraftState = customInstructionsDraftState
        self.cliSignInDrawerState = cliSignInDrawerState ?? CLISignInDrawerState(authController: cliAuthController)
    }
}

// MARK: - 5-Tab Root View (DESIGN.md §6.5)

@MainActor
public struct SkydiveSettingsRootView: View {
    public static let m1Tabs: [SettingsTabID] = SettingsTabID.allCases
    public static let allTabs: [SettingsTabID] = SettingsTabID.allCases

    private let coordinator: any SessionCoordinating
    private let viewState: SkydiveSettingsViewState
    private let effectiveAppearanceOverride: NSAppearance?
    private let onAppearanceChanged: ((AppearanceMode) -> Void)?

    public init(
        coordinator: any SessionCoordinating,
        viewState: SkydiveSettingsViewState = SkydiveSettingsViewState(),
        effectiveAppearanceOverride: NSAppearance? = nil,
        onAppearanceChanged: ((AppearanceMode) -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.viewState = viewState
        self.effectiveAppearanceOverride = effectiveAppearanceOverride
        self.onAppearanceChanged = onAppearanceChanged
    }

    public var body: some View {
        let theme = SkydiveTheme.resolveForAppAppearance(
            appearanceMode: coordinator.appearanceMode,
            effectiveAppearance: effectiveAppearanceOverride ?? NSApp?.effectiveAppearance
        )

        VStack(alignment: .leading, spacing: 0) {
            tabBarHeader(theme: theme)

            Rectangle()
                .fill(theme.border.color)
                .frame(height: 1)

            activeTabContent(theme: theme)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(theme.surfacePrimary.color)
        .background(
            settingsRootAXBridge
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .environment(\.skydiveTheme, theme)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.root")
    }

    private var settingsRootAXBridge: SkydiveAXBridgeRepresentable {
        let state = viewState
        let activeCoordinator = coordinator
        return SkydiveAXBridgeRepresentable {
            let activeTab = state.selectedTab
            let tabButtons: [NSView] = Self.allTabs.map { tab in
                SkydiveAXButtonNode(
                    identifier: "settings.tab.\(tab.rawValue)",
                    label: tab.title,
                    actionHandler: {
                        state.selectedTab = tab
                    }
                )
            }
            let tabBarGroup = SkydiveAXGroupNode(
                identifier: "settings.tabBar",
                label: "Settings Tab Bar",
                children: tabButtons
            )
            let activeContentGroup = SkydiveAXGroupNode(
                identifier: "settings.tabContent.\(activeTab.rawValue)",
                label: activeTab.title
            )
            let rootGroup = SkydiveAXGroupNode(
                identifier: "settings.root",
                label: "Skydive Settings",
                children: [tabBarGroup, activeContentGroup]
            )
            let signature = "settingsRoot|\(activeTab.rawValue)|\(activeCoordinator.appearanceMode.rawValue)"
            return (signature, [rootGroup])
        }
    }

    private func tabBarHeader(theme: SkydiveTheme) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(Self.allTabs.enumerated()), id: \.element) { index, tab in
                let isSelected = (viewState.selectedTab == tab)
                let shortcutKey = KeyEquivalent(Character("\(index + 1)"))

                Button {
                    viewState.selectedTab = tab
                } label: {
                    Text(tab.title)
                        .font(FontLoader.bodyFont(size: 12, weight: isSelected ? .semiBold : .medium))
                        .lineLimit(1)
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: isSelected ? .activeCyan : .neutral,
                        cornerRadius: 6,
                        horizontalPadding: 8,
                        verticalPadding: 6
                    )
                )
                .keyboardShortcut(shortcutKey, modifiers: .command)
                .accessibilityLabel(tab.title)
                .accessibilityIdentifier("settings.tab.\(tab.rawValue)")
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(theme.surfaceElevated.color)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tabBar")
    }

    @ViewBuilder
    private func activeTabContent(theme: SkydiveTheme) -> some View {
        switch viewState.selectedTab {
        case .permissionsAndReadiness:
            PermissionsSettingsTabView(
                coordinator: coordinator,
                theme: theme
            )

        case .modelsAndAccounts:
            ModelsAccountsSettingsTabView(
                coordinator: coordinator,
                draftState: viewState.modelPickerDraftState,
                cliSignInDrawerState: viewState.cliSignInDrawerState,
                theme: theme
            )

        case .interactionAndSpeed:
            InteractionSpeedSettingsTabView(
                coordinator: coordinator,
                theme: theme
            )

        case .customInstructions:
            CustomInstructionsSettingsTabView(
                coordinator: coordinator,
                draftState: viewState.customInstructionsDraftState,
                theme: theme
            )

        case .appearanceAndPrivacy:
            AppearancePrivacySettingsTabView(
                coordinator: coordinator,
                theme: theme,
                onAppearanceChanged: onAppearanceChanged
            )
        }
    }
}

// MARK: - Non-Modal SkydiveSettingsWindow Publishing Global Top-Left Quartz Rect

@MainActor
public final class SkydiveSettingsWindow: NSWindow {
    public static let defaultContentSize = CGSize(width: 780, height: 620)
    public static let minimumWindowSize = CGSize(width: 680, height: 480)
    public static let windowTitle = "Skydive Settings"

    public private(set) var theme: SkydiveTheme
    public var ownSurfaceBox: OwnSurfaceBox?
    public var onQuartzFrameChanged: ((CGRect?) -> Void)?
    public var onOwnSurfaceChanged: ((OwnSurfaceSnapshot) -> Void)?
    fileprivate var onSelectTabShortcut: ((SettingsTabID) -> Void)?

    private let primaryDisplayHeightProvider: @Sendable () -> CGFloat

    public init(
        contentRect: NSRect = NSRect(origin: .zero, size: SkydiveSettingsWindow.defaultContentSize),
        theme: SkydiveTheme = .dark,
        ownSurfaceBox: OwnSurfaceBox? = nil,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            SkydiveSettingsWindow.primaryDisplayHeightPt()
        }
    ) {
        self.theme = theme
        self.ownSurfaceBox = ownSurfaceBox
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

    /// Always queries `CGDisplayBounds(CGMainDisplayID()).height`, never the key-window display accessor.
    nonisolated public static func primaryDisplayHeightPt() -> CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    /// Visible frame of the primary zero-origin display (`NSScreen.screens.first`), never the key-window display accessor.
    public static func primaryVisibleScreenFrameAppKit() -> CGRect {
        if let zeroOriginScreen = NSScreen.screens.first {
            return zeroOriginScreen.visibleFrame
        }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
    }

    public static func centeredAppKitFrame(
        windowSize: CGSize = defaultContentSize,
        visibleScreenFrameAppKit: CGRect = primaryVisibleScreenFrameAppKit()
    ) -> CGRect {
        let originX = visibleScreenFrameAppKit.minX + floor((visibleScreenFrameAppKit.width - windowSize.width) / 2.0)
        let originY = visibleScreenFrameAppKit.minY + floor((visibleScreenFrameAppKit.height - windowSize.height) / 2.0)
        return CGRect(x: originX, y: originY, width: windowSize.width, height: windowSize.height)
    }

    /// Global top-left Quartz rect computed via `QuartzScreenGeometry` (`CGDisplayBounds(CGMainDisplayID()).height`).
    public var frameQuartzPt: CGRect {
        frameQuartzPt(primaryScreenHeightPt: primaryDisplayHeightProvider())
    }

    public func frameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect {
        QuartzScreenGeometry.quartzRect(
            fromAppKit: frame,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    /// Returns `frameQuartzPt` while on-screen and non-miniaturised, or `nil` when hidden/closed/miniaturised.
    public var visibleFrameQuartzPt: CGRect? {
        visibleFrameQuartzPt(primaryScreenHeightPt: primaryDisplayHeightProvider())
    }

    public func visibleFrameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect? {
        (isVisible && !isMiniaturized)
            ? frameQuartzPt(primaryScreenHeightPt: primaryScreenHeightPt)
            : nil
    }

    public func currentOwnSurfaceSnapshot(
        primaryScreenHeightPt: CGFloat? = nil
    ) -> OwnSurfaceSnapshot {
        let resolvedHeight = primaryScreenHeightPt ?? primaryDisplayHeightProvider()
        let settingsRect = visibleFrameQuartzPt(primaryScreenHeightPt: resolvedHeight)
        if let existing = ownSurfaceBox?.read() {
            return OwnSurfaceSnapshot(
                hudRectQuartzPt: existing.hudRectQuartzPt,
                settingsRectQuartzPt: settingsRect,
                onboardingRectQuartzPt: existing.onboardingRectQuartzPt,
                overlayDismissRectsQuartzPt: existing.overlayDismissRectsQuartzPt,
                isComposerFocused: existing.isComposerFocused
            )
        }
        return OwnSurfaceSnapshot(settingsRectQuartzPt: settingsRect)
    }

    public func applyTheme(_ updatedTheme: SkydiveTheme) {
        self.theme = updatedTheme
        self.isOpaque = true
        self.backgroundColor = updatedTheme.surfacePrimary.nsColor
        self.appearance = NSAppearance(named: (updatedTheme.scheme == .light) ? .aqua : .darkAqua)
        self.animationBehavior = SkydiveTheme.isSystemReduceMotionEnabled ? .none : .documentWindow
    }

    @discardableResult
    public func publishOwnSurfaceGeometry(
        primaryScreenHeightPt: CGFloat? = nil
    ) -> OwnSurfaceSnapshot {
        let resolvedHeight = primaryScreenHeightPt ?? primaryDisplayHeightProvider()
        let visibleQuartzRect = visibleFrameQuartzPt(primaryScreenHeightPt: resolvedHeight)

        let snapshot: OwnSurfaceSnapshot
        if let ownSurfaceBox {
            ownSurfaceBox.update { current in
                current.settingsRectQuartzPt = visibleQuartzRect
            }
            snapshot = ownSurfaceBox.read()
        } else {
            snapshot = OwnSurfaceSnapshot(settingsRectQuartzPt: visibleQuartzRect)
        }

        onQuartzFrameChanged?(visibleQuartzRect)
        onOwnSurfaceChanged?(snapshot)
        return snapshot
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

    override public func makeKeyAndOrderFront(_ sender: Any?) {
        super.makeKeyAndOrderFront(sender)
        publishOwnSurfaceGeometry()
    }

    override public func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        publishOwnSurfaceGeometry()
    }

    override public func miniaturize(_ sender: Any?) {
        super.miniaturize(sender)
        publishOwnSurfaceGeometry()
    }

    override public func deminiaturize(_ sender: Any?) {
        super.deminiaturize(sender)
        publishOwnSurfaceGeometry()
    }

    override public func close() {
        super.close()
        publishOwnSurfaceGeometry()
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command],
           let chars = event.charactersIgnoringModifiers,
           chars.count == 1,
           let digit = Int(chars),
           let tab = SkydiveSettingsWindowController.tab(forCommandDigit: digit) {
            onSelectTabShortcut?(tab)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func configureNonModalWindowBehavior() {
        title = Self.windowTitle
        isReleasedWhenClosed = false
        level = .normal
        hidesOnDeactivate = false
        minSize = Self.minimumWindowSize
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }
}

// MARK: - Non-Modal 5-Tab NSWindowController

@MainActor
public final class SkydiveSettingsWindowController: NSWindowController, NSWindowDelegate {
    public static let availableTabs: [SettingsTabID] = SettingsTabID.allCases

    public let settingsWindow: SkydiveSettingsWindow
    public let viewState: SkydiveSettingsViewState

    private let coordinator: any SessionCoordinating
    private var hasPlacedInitialWindowFrame: Bool = false
    private var isTrackingAppearance: Bool = false

    public var selectedTab: SettingsTabID {
        get { viewState.selectedTab }
        set { viewState.selectedTab = newValue }
    }

    public var ownSurfaceBox: OwnSurfaceBox? {
        get { settingsWindow.ownSurfaceBox }
        set { settingsWindow.ownSurfaceBox = newValue }
    }

    public var onQuartzFrameChanged: ((CGRect?) -> Void)? {
        get { settingsWindow.onQuartzFrameChanged }
        set { settingsWindow.onQuartzFrameChanged = newValue }
    }

    public var onOwnSurfaceChanged: ((OwnSurfaceSnapshot) -> Void)? {
        get { settingsWindow.onOwnSurfaceChanged }
        set { settingsWindow.onOwnSurfaceChanged = newValue }
    }

    public var frameQuartzPt: CGRect {
        settingsWindow.frameQuartzPt
    }

    public var visibleFrameQuartzPt: CGRect? {
        settingsWindow.visibleFrameQuartzPt
    }

    nonisolated public static func primaryDisplayHeightPt() -> CGFloat {
        SkydiveSettingsWindow.primaryDisplayHeightPt()
    }

    public static func tab(forCommandDigit digit: Int) -> SettingsTabID? {
        let index = digit - 1
        guard index >= 0, index < availableTabs.count else {
            return nil
        }
        return availableTabs[index]
    }

    public init(
        coordinator: any SessionCoordinating,
        initialTab: SettingsTabID = .permissionsAndReadiness,
        contentRect: NSRect? = nil,
        ownSurfaceBox: OwnSurfaceBox? = nil,
        cliAuthController: (any CLIRuntimeAuthControlling)? = nil,
        installOpenSettingsHandler: Bool = true,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            SkydiveSettingsWindow.primaryDisplayHeightPt()
        }
    ) {
        self.coordinator = coordinator
        self.viewState = SkydiveSettingsViewState(
            selectedTab: initialTab,
            cliAuthController: cliAuthController
        )

        let resolvedTheme = SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode)
        let initialFrame: NSRect
        if let contentRect {
            initialFrame = contentRect
            self.hasPlacedInitialWindowFrame = true
        } else {
            initialFrame = SkydiveSettingsWindow.centeredAppKitFrame()
            self.hasPlacedInitialWindowFrame = true
        }

        let createdWindow = SkydiveSettingsWindow(
            contentRect: initialFrame,
            theme: resolvedTheme,
            ownSurfaceBox: ownSurfaceBox,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider
        )
        self.settingsWindow = createdWindow

        super.init(window: createdWindow)

        createdWindow.delegate = self
        createdWindow.onSelectTabShortcut = { [weak self] tab in
            self?.selectTab(tab)
        }
        installRootHostingView()

        if installOpenSettingsHandler {
            coordinator.onOpenSettingsTab = { [weak self] tab in
                self?.showSettings(tab: tab)
            }
            if let uiStore = coordinator as? SessionUIStore {
                uiStore.onOpenSignInOrUpdateKey = { [weak self] in
                    self?.openSignInOrUpdateKeyDrawer(makeKey: true)
                }
            }
        }

        startObservingAppearanceChanges()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func frameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect {
        settingsWindow.frameQuartzPt(primaryScreenHeightPt: primaryScreenHeightPt)
    }

    public func visibleFrameQuartzPt(primaryScreenHeightPt: CGFloat) -> CGRect? {
        settingsWindow.visibleFrameQuartzPt(primaryScreenHeightPt: primaryScreenHeightPt)
    }

    public func currentOwnSurfaceSnapshot(primaryScreenHeightPt: CGFloat? = nil) -> OwnSurfaceSnapshot {
        settingsWindow.currentOwnSurfaceSnapshot(primaryScreenHeightPt: primaryScreenHeightPt)
    }

    @discardableResult
    public func publishOwnSurfaceGeometry(primaryScreenHeightPt: CGFloat? = nil) -> OwnSurfaceSnapshot {
        settingsWindow.publishOwnSurfaceGeometry(primaryScreenHeightPt: primaryScreenHeightPt)
    }

    public func selectTab(_ tab: SettingsTabID) {
        viewState.selectedTab = tab
    }

    /// Shows the Settings window non-modally (`0` modal loops, `0` sheets), updating `selectedTab` if supplied
    /// and immediately publishing its global top-left Quartz rect for own-surface registration.
    public func showSettings(
        tab: SettingsTabID? = nil,
        makeKey: Bool = true
    ) {
        if let tab {
            viewState.selectedTab = tab
        }
        if !hasPlacedInitialWindowFrame {
            let centered = SkydiveSettingsWindow.centeredAppKitFrame(windowSize: settingsWindow.frame.size)
            settingsWindow.setFrame(centered, display: false)
            hasPlacedInitialWindowFrame = true
        }
        syncWindowThemeWithCoordinator()

        if settingsWindow.isMiniaturized {
            settingsWindow.deminiaturize(nil)
        }
        if makeKey {
            settingsWindow.makeKeyAndOrderFront(nil)
        } else {
            settingsWindow.orderFront(nil)
        }
        settingsWindow.publishOwnSurfaceGeometry()
    }

    public func closeSettings() {
        settingsWindow.orderOut(nil)
        settingsWindow.publishOwnSurfaceGeometry()
    }

    /// Opens Settings non-modally on Tab 2 (`Models & Accounts`) and expands the inline API key / endpoint
    /// editor for the currently selected endpoint (or opens the custom endpoint drawer when none is stored).
    public func openSignInOrUpdateKeyDrawer(makeKey: Bool = true) {
        let draftState = viewState.modelPickerDraftState
        switch coordinator.savedModelSelection {
        case .configuredEndpoint(let endpointID):
            if let matching = coordinator.endpointConfigurations.first(where: { $0.id == endpointID }) {
                if matching.preset == .codexCLI {
                    viewState.cliSignInDrawerState.selectRuntime(.codexCLI)
                    viewState.cliSignInDrawerState.isExpanded = true
                } else if matching.preset == .claudeCodeCLI {
                    viewState.cliSignInDrawerState.selectRuntime(.claudeCodeCLI)
                    viewState.cliSignInDrawerState.isExpanded = true
                } else {
                    if draftState.endpointDrafts[endpointID] == nil {
                        draftState.endpointDrafts[endpointID] = ModelPickerDraftState.EndpointFormDraft(from: matching)
                    }
                    draftState.expandedEditorEndpointID = endpointID
                }
            } else if let firstStored = coordinator.endpointConfigurations.first {
                if draftState.endpointDrafts[firstStored.id] == nil {
                    draftState.endpointDrafts[firstStored.id] = ModelPickerDraftState.EndpointFormDraft(from: firstStored)
                }
                draftState.expandedEditorEndpointID = firstStored.id
            } else {
                draftState.isNewCustomEndpointDrawerExpanded = true
            }
        case .appleFoundationModels:
            if let firstStored = coordinator.endpointConfigurations.first {
                if draftState.endpointDrafts[firstStored.id] == nil {
                    draftState.endpointDrafts[firstStored.id] = ModelPickerDraftState.EndpointFormDraft(from: firstStored)
                }
                draftState.expandedEditorEndpointID = firstStored.id
            } else {
                draftState.isNewCustomEndpointDrawerExpanded = true
            }
        }
        showSettings(tab: .modelsAndAccounts, makeKey: makeKey)
    }

    // MARK: - NSWindowDelegate

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeSettings()
        return false
    }

    public func windowDidMove(_ notification: Notification) {
        settingsWindow.publishOwnSurfaceGeometry()
    }

    public func windowDidResize(_ notification: Notification) {
        settingsWindow.publishOwnSurfaceGeometry()
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        settingsWindow.publishOwnSurfaceGeometry()
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        settingsWindow.publishOwnSurfaceGeometry()
    }

    public func windowWillClose(_ notification: Notification) {
        settingsWindow.orderOut(nil)
        settingsWindow.publishOwnSurfaceGeometry()
    }

    // MARK: - Hosting & Theme Synchronization

    private func installRootHostingView() {
        let rootView = SkydiveSettingsRootView(
            coordinator: coordinator,
            viewState: viewState,
            onAppearanceChanged: { [weak self] mode in
                guard let self else {
                    return
                }
                let updatedTheme = SkydiveTheme.resolveForAppAppearance(appearanceMode: mode)
                self.settingsWindow.applyTheme(updatedTheme)
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: settingsWindow.contentLayoutRect.size)
        hostingView.autoresizingMask = [.width, .height]
        settingsWindow.contentView = hostingView
        settingsWindow.publishOwnSurfaceGeometry()
    }

    private func syncWindowThemeWithCoordinator() {
        let resolvedTheme = SkydiveTheme.resolveForAppAppearance(appearanceMode: coordinator.appearanceMode)
        if settingsWindow.theme != resolvedTheme {
            settingsWindow.applyTheme(resolvedTheme)
        }
    }

    private func startObservingAppearanceChanges() {
        guard !isTrackingAppearance else {
            return
        }
        isTrackingAppearance = true
        observeAppearanceChanges()
    }

    private func observeAppearanceChanges() {
        withObservationTracking {
            _ = coordinator.appearanceMode
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                self.syncWindowThemeWithCoordinator()
                self.observeAppearanceChanges()
            }
        }
    }
}

// MARK: - Shared AppKit Accessibility Shadow Bridge for Headless NSHostingView & Live AX Walkers

@MainActor
final class SkydiveAXGroupNode: NSView {
    init(
        identifier: String,
        role: NSAccessibility.Role = .group,
        label: String,
        value: String? = nil,
        children: [NSView] = []
    ) {
        super.init(frame: .zero)
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(role)
        self.setAccessibilityLabel(label)
        self.setAccessibilityIdentifier(identifier)
        if let value {
            self.setAccessibilityValue(value)
        }
        for child in children {
            addSubview(child)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {}
    override func accessibilityChildren() -> [Any]? { subviews }
}

@MainActor
final class SkydiveAXTextNode: NSView {
    init(identifier: String, text: String) {
        super.init(frame: .zero)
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

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {}
}

@MainActor
final class SkydiveAXButtonNode: NSButton {
    private let actionHandler: @MainActor () -> Void

    init(
        identifier: String,
        label: String,
        isEnabledFlag: Bool = true,
        actionHandler: @escaping @MainActor () -> Void
    ) {
        self.actionHandler = actionHandler
        super.init(frame: .zero)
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

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
final class SkydiveAXCheckBoxNode: NSButton {
    private var isCheckedState: Bool
    private let onToggle: @MainActor (Bool) -> Void

    init(
        identifier: String,
        label: String,
        isChecked: Bool,
        isEnabledFlag: Bool = true,
        onToggle: @escaping @MainActor (Bool) -> Void
    ) {
        self.isCheckedState = isChecked
        self.onToggle = onToggle
        super.init(frame: .zero)
        self.setButtonType(.switch)
        self.title = label
        self.isBordered = false
        self.state = isChecked ? .on : .off
        self.isEnabled = isEnabledFlag
        self.refusesFirstResponder = true
        self.target = self
        self.action = #selector(invokeToggleAction)
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.checkBox)
        self.setAccessibilityTitle(label)
        self.setAccessibilityLabel(label)
        self.setAccessibilityValue(NSNumber(value: isChecked ? 1 : 0))
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {}

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else {
            return false
        }
        let next = !isCheckedState
        isCheckedState = next
        state = next ? .on : .off
        setAccessibilityValue(NSNumber(value: next ? 1 : 0))
        onToggle(next)
        return true
    }

    @objc
    private func invokeToggleAction() {
        _ = accessibilityPerformPress()
    }
}

@MainActor
final class SkydiveAXTextFieldNode: NSView {
    private var currentTextValue: String
    private let onTextChange: @MainActor (String) -> Void

    init(
        identifier: String,
        label: String,
        textValue: String,
        onTextChange: @escaping @MainActor (String) -> Void
    ) {
        self.currentTextValue = textValue
        self.onTextChange = onTextChange
        super.init(frame: .zero)
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.textField)
        self.setAccessibilityLabel(label)
        self.setAccessibilityValue(textValue)
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {}

    override func accessibilityValue() -> Any? {
        currentTextValue
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        if let updated = accessibilityValue as? String {
            currentTextValue = updated
            super.setAccessibilityValue(updated)
            onTextChange(updated)
        }
    }
}

@MainActor
final class SkydiveAXContainerView: NSView {
    var builder: (@MainActor () -> (signature: String, nodes: [NSView]))?
    private var lastSignature: String?
    private var hasSynchronized = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {}

    override func layout() {
        super.layout()
        synchronizeNodes()
    }

    override func accessibilityChildren() -> [Any]? {
        synchronizeNodes()
        return subviews
    }

    func synchronizeNodes() {
        guard let builder else {
            return
        }
        let (signature, newNodes) = builder()
        if hasSynchronized && signature == lastSignature {
            return
        }
        hasSynchronized = true
        lastSignature = signature
        for existing in subviews {
            existing.removeFromSuperview()
        }
        for node in newNodes {
            addSubview(node)
        }
    }
}

@MainActor
struct SkydiveAXBridgeRepresentable: NSViewRepresentable {
    let build: @MainActor () -> (signature: String, nodes: [NSView])

    func makeNSView(context: Context) -> SkydiveAXContainerView {
        let container = SkydiveAXContainerView(frame: .zero)
        container.builder = build
        container.synchronizeNodes()
        return container
    }

    func updateNSView(_ nsView: SkydiveAXContainerView, context: Context) {
        nsView.builder = build
        nsView.synchronizeNodes()
    }
}
