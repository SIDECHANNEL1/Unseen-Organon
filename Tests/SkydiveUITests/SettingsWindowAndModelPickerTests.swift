import AppKit
import CoreGraphics
import Foundation
import Observation
import os
import SkydiveCore
@testable import SkydiveOrchestrator
import SkydiveUI
import SwiftUI
import XCTest

// MARK: - Recording SessionCoordinating Test Double (Zero Network / Zero Host TCC Mutation)

@MainActor
@Observable
private final class RecordingSettingsSessionCoordinator: SessionCoordinating {
    var sessionState: SessionState = .idle
    var inputModality: InputModality = .text
    var actionSpeedProfile: ActionSpeedProfile = .balanced
    var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    var transcriptEntries: [TranscriptEntry] = []
    var turnInspectorEntries: [TurnInspectorEntry] = []
    var isTurnInspectorPresented: Bool = false
    var hasActiveOverlays: Bool = false

    var hasCompletedInitialOnboarding: Bool = true
    var permissionStatuses: [PermissionKind: Bool] = [
        .screenRecording: true,
        .accessibility: true,
        .inputMonitoring: false,
        .microphone: false
    ]
    var supportedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var installedSpeechLocales: Set<String> = ["ja_JP"]
    var selectedSpeechLocale: String = "ja_JP"
    var hasAudioInputDevice: Bool = false
    var savedModelSelection: SavedModelSelection = .appleFoundationModels
    var endpointConfigurations: [EndpointConfiguration] = []
    var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]
    var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    var lastQuotaOrLimitNotice: String? = nil
    var summonShortcut: KeyboardShortcutSpec = .defaultControlSpace
    var initialInputModalityPreference: InputModality = .text
    var ttsVoiceIdentifier: String? = nil
    var ttsRate: Float = 0.5
    var isTTSMuted: Bool = false
    var appearanceMode: AppearanceMode = .dark
    var hudSnapCorner: HUDSnapCorner = .topCenter
    var isEvalJSONLLoggingEnabled: Bool = false
    var onOpenSettingsTab: ((SettingsTabID) -> Void)? = nil

    var refreshReadinessCount: Int = 0
    var openedSettingsTargets: [SettingsNavigationTarget] = []
    var requestedSpeechInstalls: [String] = []
    var selectedModelHistory: [SavedModelSelection] = []
    var upsertedEndpoints: [(config: EndpointConfiguration, apiKey: String?)] = []
    var acknowledgedEndpointIDs: [UUID] = []
    var probedEndpointIDs: [UUID] = []
    var handledInlineControls: [InlineControlID] = []
    var clearTurnInspectorCount: Int = 0
    var evalJSONLToggleHistory: [Bool] = []

    // M3 microphone grant & speech pack progress properties (defaults preserve M1b tests unchanged)
    var microphoneAuthorizationStateOverride: MicrophoneAuthorizationState? = nil
    var microphoneAuthorizationState: MicrophoneAuthorizationState {
        microphoneAuthorizationStateOverride ?? ((permissionStatuses[.microphone] ?? false) ? .authorized : .denied)
    }
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    var requestMicrophonePermissionCallCount: Int = 0
    var nextMicrophonePermissionGrantResult: Bool = true

    func requestMicrophonePermissionIfNotDetermined() async -> Bool {
        guard microphoneAuthorizationState == .notDetermined else {
            return microphoneAuthorizationState == .authorized
        }
        requestMicrophonePermissionCallCount += 1
        let granted = nextMicrophonePermissionGrantResult
        permissionStatuses[.microphone] = granted
        microphoneAuthorizationStateOverride = granted ? .authorized : .denied
        return granted
    }

    func submitUserText(_ text: String) {}
    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}

    func toggleInputModality() {
        inputModality = inputModality.toggled
    }

    func setMicMuted(_ muted: Bool) {
        sessionState = muted ? .muted : .listening
    }

    func setActionSpeedProfile(_ profile: ActionSpeedProfile) {
        actionSpeedProfile = profile
    }

    func stopSession() {
        sessionState = .stopped
    }

    func resumeSession() {
        sessionState = .idle
    }

    func resumeTaskOnlyMuted() {
        sessionState = .muted
    }

    func clearAnnotations() {
        hasActiveOverlays = false
    }

    func handleInlineControl(_ control: InlineControlID) {
        handledInlineControls.append(control)
        switch control {
        case .modelSelector, .selectModel, .signInOrUpdateKey:
            onOpenSettingsTab?(.modelsAndAccounts)
        default:
            break
        }
    }

    func refreshSystemReadiness() {
        refreshReadinessCount += 1
    }

    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {
        openedSettingsTargets.append(target)
    }

    func requestSpeechPackInstall(locale: String) {
        requestedSpeechInstalls.append(locale)
    }

    func startWithTextOnly() {
        hasCompletedInitialOnboarding = true
        inputModality = .text
    }

    func selectModel(_ selection: SavedModelSelection) {
        savedModelSelection = selection
        selectedModelHistory.append(selection)
    }

    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {
        upsertedEndpoints.append((config: config, apiKey: apiKey))
        if let idx = endpointConfigurations.firstIndex(where: { $0.id == config.id }) {
            endpointConfigurations[idx] = config
        } else {
            endpointConfigurations.append(config)
        }
    }

    func acknowledgeExternalRoute(for endpointID: UUID) {
        acknowledgedEndpointIDs.append(endpointID)
        if let idx = endpointConfigurations.firstIndex(where: { $0.id == endpointID }) {
            endpointConfigurations[idx].externalRouteAcknowledged = true
        }
    }

    func testConnectionAndCapabilities(for endpointID: UUID) {
        probedEndpointIDs.append(endpointID)
    }

    func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) {
        summonShortcut = shortcut
    }

    func setInitialInputModalityPreference(_ modality: InputModality) {
        initialInputModalityPreference = modality
    }

    func setSelectedSpeechLocale(_ locale: String) {
        selectedSpeechLocale = locale
    }

    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {
        ttsVoiceIdentifier = voiceID
        ttsRate = rate
        isTTSMuted = muted
    }

    func setAppearanceMode(_ mode: AppearanceMode) {
        appearanceMode = mode
    }

    func setHUDSnapCorner(_ corner: HUDSnapCorner) {
        hudSnapCorner = corner
    }

    func clearTurnInspector() {
        clearTurnInspectorCount += 1
        turnInspectorEntries.removeAll()
    }

    func setEvalJSONLLoggingEnabled(_ enabled: Bool) {
        isEvalJSONLLoggingEnabled = enabled
        evalJSONLToggleHistory.append(enabled)
    }
}

final class SettingsWindowAndModelPickerTests: XCTestCase {
    @MainActor
    func testSettingsWindowExposesExactFiveDesignSection6_5TabsAndRoutesInlineControls() {
        XCTAssertEqual(
            SkydiveSettingsWindowController.availableTabs,
            [
                .permissionsAndReadiness,
                .modelsAndAccounts,
                .interactionAndSpeed,
                .customInstructions,
                .appearanceAndPrivacy
            ]
        )
        XCTAssertEqual(
            SkydiveSettingsWindowController.availableTabs.map(\.title),
            [
                "Permissions & Readiness",
                "Models & Accounts",
                "Interaction & Speed",
                "Custom Instructions",
                "Appearance & Privacy"
            ]
        )
        XCTAssertEqual(SkydiveSettingsRootView.m1Tabs.count, 5)
        XCTAssertTrue(
            SkydiveSettingsWindowController.availableTabs.map(\.title).contains("Custom Instructions"),
            "Milestone 3 activates the Custom Instructions tab in DESIGN.md §6.5 order"
        )

        let coordinator = RecordingSettingsSessionCoordinator()
        let controller = SkydiveSettingsWindowController(
            coordinator: coordinator,
            initialTab: .permissionsAndReadiness,
            contentRect: NSRect(x: 120, y: 140, width: 780, height: 620)
        )
        defer { controller.closeSettings() }

        XCTAssertEqual(controller.selectedTab, .permissionsAndReadiness)
        XCTAssertFalse(controller.settingsWindow.isVisible)

        // Switching through all 5 tabs lays out cleanly with zero blur views.
        for tab in SettingsTabID.allCases {
            controller.selectTab(tab)
            XCTAssertEqual(controller.selectedTab, tab)
            controller.settingsWindow.contentView?.layoutSubtreeIfNeeded()
            if let contentView = controller.settingsWindow.contentView {
                XCTAssertFalse(
                    containsBlurEffectView(in: contentView),
                    "Tab \(tab.title) must contain zero translucent blur views"
                )
            }
        }

        // Inline HUD control `[ Select Model… ]` opens Settings non-modally directly on Tab 2 (`Models & Accounts`).
        controller.selectTab(.appearanceAndPrivacy)
        coordinator.handleInlineControl(.selectModel)
        XCTAssertTrue(controller.settingsWindow.isVisible)
        XCTAssertEqual(controller.selectedTab, .modelsAndAccounts)

        controller.closeSettings()
        XCTAssertFalse(controller.settingsWindow.isVisible)

        // Inline HUD control `[ Sign In / Update Key… ]` also opens Tab 2 non-modally.
        coordinator.handleInlineControl(.signInOrUpdateKey)
        XCTAssertTrue(controller.settingsWindow.isVisible)
        XCTAssertEqual(controller.selectedTab, .modelsAndAccounts)
    }

    @MainActor
    func testSettingsWindowIsNonModalOpaqueZeroBlurAndSupportsThemeSwitching() {
        let siblingWindow = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 420, height: 280),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        siblingWindow.isReleasedWhenClosed = false
        defer { siblingWindow.close() }
        siblingWindow.makeKeyAndOrderFront(nil)

        let coordinator = RecordingSettingsSessionCoordinator()
        let controller = SkydiveSettingsWindowController(
            coordinator: coordinator,
            contentRect: NSRect(x: 160, y: 180, width: 780, height: 620)
        )
        defer { controller.closeSettings() }

        let window = controller.settingsWindow
        XCTAssertEqual(window.title, "Skydive Settings")
        XCTAssertEqual(window.level, .normal)
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertFalse(window.hidesOnDeactivate)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertTrue(window.styleMask.contains(.miniaturizable))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.isOpaque)
        XCTAssertEqual(window.backgroundColor.alphaComponent, 1.0, accuracy: 0.0001)
        XCTAssertEqual(window.theme, .dark)

        controller.showSettings(tab: .modelsAndAccounts, makeKey: false)
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(NSApp?.modalWindow, "SkydiveSettingsWindow must never enter an AppKit modal loop")
        XCTAssertNil(window.sheetParent, "SkydiveSettingsWindow must never attach as a modal sheet")
        XCTAssertNil(window.attachedSheet, "SkydiveSettingsWindow must never present an attached modal sheet")

        window.contentView?.layoutSubtreeIfNeeded()
        if let rootContent = window.contentView {
            XCTAssertFalse(containsBlurEffectView(in: rootContent))
        }

        // Switching theme to Light updates opaque window chrome immediately.
        coordinator.setAppearanceMode(.light)
        window.applyTheme(SkydiveTheme.resolve(appearanceMode: coordinator.appearanceMode))
        XCTAssertEqual(window.theme, .light)
        XCTAssertTrue(window.isOpaque)
        XCTAssertEqual(window.backgroundColor.alphaComponent, 1.0, accuracy: 0.0001)

        // Titlebar close delegates through `windowShouldClose` -> orders out without releasing or destroying window.
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertFalse(window.isVisible)

        // Re-opening after close succeeds cleanly.
        controller.showSettings(tab: .appearanceAndPrivacy)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(controller.selectedTab, .appearanceAndPrivacy)
    }

    @MainActor
    func testSettingsWindowPublishesQuartzRectViaMainDisplayIDPreservesSiblingSurfacesAndClearsOnClose() {
        let hostMainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        XCTAssertEqual(SkydiveSettingsWindow.primaryDisplayHeightPt(), hostMainDisplayHeight)
        XCTAssertEqual(SkydiveSettingsWindowController.primaryDisplayHeightPt(), hostMainDisplayHeight)

        let existingHUDRect = CGRect(x: 330, y: 20, width: 780, height: 156)
        let existingOnboardingRect = CGRect(x: 420, y: 240, width: 560, height: 420)
        let ownSurfaceBox = OwnSurfaceBox(
            initialSnapshot: OwnSurfaceSnapshot(
                hudRectQuartzPt: existingHUDRect,
                settingsRectQuartzPt: nil,
                onboardingRectQuartzPt: existingOnboardingRect,
                overlayDismissRectsQuartzPt: [],
                isComposerFocused: true
            )
        )

        let syntheticPrimaryHeightPt: CGFloat = 1_080.0
        let coordinator = RecordingSettingsSessionCoordinator()
        let controller = SkydiveSettingsWindowController(
            coordinator: coordinator,
            initialTab: .permissionsAndReadiness,
            contentRect: NSRect(x: 150, y: 260, width: 780, height: 620),
            ownSurfaceBox: ownSurfaceBox,
            primaryDisplayHeightProvider: { syntheticPrimaryHeightPt }
        )
        defer { controller.closeSettings() }

        var publishedQuartzRects: [CGRect?] = []
        var publishedSnapshots: [OwnSurfaceSnapshot] = []
        controller.onQuartzFrameChanged = { publishedQuartzRects.append($0) }
        controller.onOwnSurfaceChanged = { publishedSnapshots.append($0) }

        // While hidden prior to showSettings, visibleFrameQuartzPt is nil so invisible window never intercepts HID clicks.
        XCTAssertFalse(controller.settingsWindow.isVisible)
        XCTAssertNil(controller.visibleFrameQuartzPt)
        XCTAssertNil(ownSurfaceBox.read().settingsRectQuartzPt)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)
        XCTAssertEqual(ownSurfaceBox.read().onboardingRectQuartzPt, existingOnboardingRect)
        XCTAssertTrue(ownSurfaceBox.read().isComposerFocused)

        // Showing Settings publishes exact top-left Quartz rect and preserves sibling own-surface fields.
        controller.showSettings(tab: .modelsAndAccounts, makeKey: false)
        let actualFrameAppKit = controller.settingsWindow.frame
        let expectedQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: actualFrameAppKit,
            primaryScreenHeightPt: syntheticPrimaryHeightPt
        )
        XCTAssertEqual(controller.frameQuartzPt, expectedQuartz)
        XCTAssertEqual(controller.visibleFrameQuartzPt, expectedQuartz)
        XCTAssertEqual(publishedQuartzRects.last ?? nil, expectedQuartz)
        XCTAssertEqual(ownSurfaceBox.read().settingsRectQuartzPt, expectedQuartz)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)
        XCTAssertEqual(ownSurfaceBox.read().onboardingRectQuartzPt, existingOnboardingRect)
        XCTAssertTrue(ownSurfaceBox.read().isComposerFocused)

        // Moving / resizing window immediately republishes updated Quartz coordinates.
        let movedFrameAppKit = NSRect(x: 240, y: 310, width: 820, height: 640)
        controller.settingsWindow.setFrame(movedFrameAppKit, display: false)
        let movedExpectedQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: controller.settingsWindow.frame,
            primaryScreenHeightPt: syntheticPrimaryHeightPt
        )
        XCTAssertEqual(controller.visibleFrameQuartzPt, movedExpectedQuartz)
        XCTAssertEqual(ownSurfaceBox.read().settingsRectQuartzPt, movedExpectedQuartz)

        // Verify direct conversion against real host `CGDisplayBounds(CGMainDisplayID()).height` as well.
        XCTAssertEqual(
            controller.frameQuartzPt(primaryScreenHeightPt: hostMainDisplayHeight),
            QuartzScreenGeometry.quartzRect(
                fromAppKit: controller.settingsWindow.frame,
                primaryScreenHeightPt: hostMainDisplayHeight
            )
        )

        // Closing clears `settingsRectQuartzPt` to nil while preserving HUD & Onboarding rects.
        controller.closeSettings()
        XCTAssertFalse(controller.settingsWindow.isVisible)
        XCTAssertNil(controller.visibleFrameQuartzPt)
        XCTAssertNil(ownSurfaceBox.read().settingsRectQuartzPt)
        XCTAssertNil(publishedSnapshots.last?.settingsRectQuartzPt)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)
        XCTAssertEqual(ownSurfaceBox.read().onboardingRectQuartzPt, existingOnboardingRect)
    }

    @MainActor
    func testModelPickerFirstLaunchAppleFMDefaultFourFieldProvenanceMLXNoticesAndZeroLMStudioAutoFallback() throws {
        let coordinator = RecordingSettingsSessionCoordinator()
        // Simulate first-launch `modelNotReady` on host Mac (`endpointConfigurations == []`).
        coordinator.sessionState = .paused(.modelUnavailable(.modelNotReady))

        let descriptor = ModelPickerDescriptor.resolve(from: coordinator)

        // 1. Apple FM remains selected as first-launch default even when `modelNotReady`; zero silent fallback to LM Studio.
        XCTAssertEqual(descriptor.savedSelection, .appleFoundationModels)
        XCTAssertTrue(descriptor.appleFMRow.isSelected)
        XCTAssertTrue(descriptor.appleFMRow.isFirstLaunchDefaultPresentation)
        XCTAssertEqual(descriptor.appleFMRow.title, "Apple Foundation Models (On-Device)")
        XCTAssertEqual(
            descriptor.appleFMRow.unavailableBannerTitle,
            "Apple Foundation Model Not Ready (modelNotReady)"
        )
        XCTAssertEqual(
            descriptor.appleFMRow.provenance.orderedDisplayFields,
            [
                "Brain / Destination: Apple FM -> This Mac",
                "Payer: Local Hardware",
                "Sent: 0 bytes external",
                "Motor: Local Mac (AX + CGEvent)"
            ]
        )
        XCTAssertTrue(coordinator.selectedModelHistory.isEmpty, "Rendering ModelPicker must never mutate selection")
        XCTAssertTrue(coordinator.upsertedEndpoints.isEmpty, "Passive presets must not auto-save during render")

        // 2. Passive presets (`LM Studio`, `Ollama`, `MLX LM`) are all present and strictly unselected.
        XCTAssertEqual(descriptor.endpointRows.map(\.configuration.preset), [.lmStudio, .ollama, .mlxLM])
        for row in descriptor.endpointRows {
            XCTAssertFalse(row.isSelected, "Preset \(row.configuration.displayName) must never auto-select")
            XCTAssertFalse(row.isConfiguredInStore)
            XCTAssertEqual(row.testConnectionButtonLabel, "Test Connection & Capabilities")
            XCTAssertEqual(
                row.provenance.orderedFieldPairs.map(\.fieldTitle),
                ["Brain / Destination", "Payer", "Sent", "Motor"]
            )
        }

        // 3. LM Studio passive preset provenance (`127.0.0.1:1234`, vision on by default, 0 bytes external).
        let lmStudioRow = try XCTUnwrap(descriptor.endpointRows.first { $0.configuration.preset == .lmStudio })
        XCTAssertEqual(lmStudioRow.configuration.displayName, "LM Studio (127.0.0.1:1234/v1)")
        XCTAssertEqual(lmStudioRow.canonicalOriginString, "http://127.0.0.1:1234")
        XCTAssertTrue(lmStudioRow.effectiveSendStillImages)
        XCTAssertTrue(lmStudioRow.effectiveStructuredJSONMode)
        XCTAssertEqual(
            lmStudioRow.provenance.orderedDisplayFields,
            [
                "Brain / Destination: LM Studio -> 127.0.0.1:1234",
                "Payer: Local Hardware",
                "Sent: 0 bytes external",
                "Motor: Local Mac (AX + CGEvent)"
            ]
        )

        // 4. MLX LM passive preset defaults `acceptsStillImages = false` and surfaces BOTH vision-off & HF download notices.
        let mlxRow = try XCTUnwrap(descriptor.endpointRows.first { $0.configuration.preset == .mlxLM })
        XCTAssertEqual(mlxRow.configuration.displayName, "MLX LM (127.0.0.1:8080)")
        XCTAssertEqual(mlxRow.canonicalOriginString, "http://127.0.0.1:8080")
        XCTAssertFalse(mlxRow.effectiveSendStillImages)
        XCTAssertNotNil(mlxRow.mlxVisionOffNotice)
        XCTAssertTrue(mlxRow.mlxVisionOffNotice?.contains("acceptsStillImages = false") == true)
        XCTAssertTrue(mlxRow.mlxVisionOffNotice?.contains("Paused: Vision Unsupported") == true)
        XCTAssertNotNil(mlxRow.mlxHuggingFaceDownloadNotice)
        XCTAssertTrue(mlxRow.mlxHuggingFaceDownloadNotice?.contains("Hugging Face") == true)
        XCTAssertEqual(
            mlxRow.provenance.orderedDisplayFields,
            [
                "Brain / Destination: MLX LM -> 127.0.0.1:8080",
                "Payer: Local Hardware",
                "Sent: 0 bytes external",
                "Motor: Local Mac (AX + CGEvent)"
            ]
        )

        // 5. Explicit user selection persists configured endpoint, and Apple FM remains re-selectable at any time.
        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)
        XCTAssertTrue(interaction.selectEndpoint(mlxRow))
        XCTAssertEqual(coordinator.savedModelSelection, .configuredEndpoint(endpointID: mlxRow.id))
        XCTAssertEqual(coordinator.endpointConfigurations.count, 1)

        let postSelectDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        XCTAssertFalse(postSelectDescriptor.appleFMRow.isSelected)
        XCTAssertEqual(
            postSelectDescriptor.endpointRows.first { $0.configuration.preset == .mlxLM }?.isSelected,
            true
        )

        interaction.selectAppleFoundationModels()
        XCTAssertEqual(coordinator.savedModelSelection, .appleFoundationModels)
    }

    @MainActor
    func testOllamaFailClosedUnverifiedRouteCloudTagsVerifiedLocalAndExplicitAcknowledgementUI() throws {
        let coordinator = RecordingSettingsSessionCoordinator()
        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)

        // 1. Unprobed passive Ollama preset fails closed to `External: Unverified Ollama Route` and blocks immediate selection.
        let initialDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        let unverifiedOllamaRow = try XCTUnwrap(
            initialDescriptor.endpointRows.first { $0.configuration.preset == .ollama }
        )
        XCTAssertEqual(unverifiedOllamaRow.ollamaLocalityBadgeLabel, "External: Unverified Ollama Route")
        XCTAssertTrue(unverifiedOllamaRow.requiresExternalRouteAcknowledgement)
        XCTAssertTrue(unverifiedOllamaRow.showsExternalRouteAcknowledgeControl)
        XCTAssertFalse(unverifiedOllamaRow.canSelectImmediately)
        XCTAssertEqual(
            unverifiedOllamaRow.externalRouteAcknowledgeButtonLabel,
            "Acknowledge External Ollama Route"
        )
        XCTAssertTrue(unverifiedOllamaRow.provenance.transmitsExternally)
        XCTAssertEqual(unverifiedOllamaRow.provenance.externalHopWarning, "External: Unverified Ollama Route")
        XCTAssertEqual(unverifiedOllamaRow.provenance.sentLabel, "Text + AX/OCR (+ROI Img)")

        // Attempting to select before acknowledgement is refused (`false`) and keeps Apple FM selected.
        XCTAssertFalse(interaction.selectEndpoint(unverifiedOllamaRow))
        XCTAssertEqual(coordinator.savedModelSelection, .appleFoundationModels)

        // 2. Clicking `[ Acknowledge External Ollama Route ]` materializes the preset, records acknowledgement, and unlocks selection.
        interaction.acknowledgeExternalOllamaRoute(unverifiedOllamaRow)
        XCTAssertEqual(coordinator.acknowledgedEndpointIDs, [unverifiedOllamaRow.id])

        let ackDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        let acknowledgedRow = try XCTUnwrap(
            ackDescriptor.endpointRows.first { $0.id == unverifiedOllamaRow.id }
        )
        XCTAssertTrue(acknowledgedRow.configuration.externalRouteAcknowledged)
        XCTAssertFalse(acknowledgedRow.requiresExternalRouteAcknowledgement)
        XCTAssertFalse(acknowledgedRow.showsExternalRouteAcknowledgeControl)
        XCTAssertTrue(acknowledgedRow.canSelectImmediately)
        XCTAssertTrue(interaction.selectEndpoint(acknowledgedRow))
        XCTAssertEqual(coordinator.savedModelSelection, .configuredEndpoint(endpointID: acknowledgedRow.id))

        // 3. Editing the Ollama model tag to a `-cloud` model resets `externalRouteAcknowledged = false` and classifies as `External: Ollama Cloud`.
        draftState.updateDraft(for: acknowledgedRow.configuration) { draft in
            draft.modelIdentifier = "qwen3-coder:480b-cloud"
        }
        XCTAssertTrue(interaction.saveEditedEndpoint(for: acknowledgedRow.configuration))

        let cloudTagDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        let cloudOllamaRow = try XCTUnwrap(
            cloudTagDescriptor.endpointRows.first { $0.id == acknowledgedRow.id }
        )
        XCTAssertEqual(cloudOllamaRow.ollamaLocalityBadgeLabel, "External: Ollama Cloud")
        XCTAssertFalse(cloudOllamaRow.configuration.externalRouteAcknowledged)
        XCTAssertTrue(cloudOllamaRow.requiresExternalRouteAcknowledgement)
        XCTAssertEqual(cloudOllamaRow.provenance.externalHopWarning, "External: Ollama Cloud")

        // Verify all 5 named DESIGN.md §3.5.3 cloud model tags classify as cloud tags locally.
        for cloudTag in [
            "qwen3-coder:480b-cloud",
            "gpt-oss:120b-cloud",
            "gpt-oss:20b-cloud",
            "deepseek-v3.1:671b-cloud",
            "glm-4.6:cloud"
        ] {
            XCTAssertTrue(
                ModelPickerDescriptor.isOllamaCloudTag(cloudTag),
                "Expected \(cloudTag) to match Ollama Cloud tag pattern"
            )
        }
        XCTAssertFalse(ModelPickerDescriptor.isOllamaCloudTag("qwen2.5-vl:7b"))

        // 4. Verified local weights (`Local Weights Verified`) report `0 bytes external` and require zero acknowledgement.
        let localVerifiedOllama = EndpointConfiguration(
            displayName: "Ollama Local VLM",
            preset: .ollama,
            baseURLString: "http://127.0.0.1:11434/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "qwen2.5-vl:7b",
            externalRouteAcknowledged: false
        )
        coordinator.upsertEndpointConfiguration(localVerifiedOllama, apiKey: nil)
        coordinator.ollamaLocalityStatuses[localVerifiedOllama.id] = .verifiedLocal(digest: "sha256:deadbeef")

        let verifiedDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        let verifiedRow = try XCTUnwrap(
            verifiedDescriptor.endpointRows.first { $0.id == localVerifiedOllama.id }
        )
        XCTAssertEqual(verifiedRow.ollamaLocalityBadgeLabel, "Local Weights Verified")
        XCTAssertFalse(verifiedRow.requiresExternalRouteAcknowledgement)
        XCTAssertTrue(verifiedRow.canSelectImmediately)
        XCTAssertFalse(verifiedRow.provenance.transmitsExternally)
        XCTAssertNil(verifiedRow.provenance.externalHopWarning)
        XCTAssertEqual(verifiedRow.provenance.sentLabel, "0 bytes external")
    }

    @MainActor
    func testConnectionAndCapabilitiesWiringProbeReadoutManualVisionJSONTogglesAndOriginEditKeyClear() throws {
        let coordinator = RecordingSettingsSessionCoordinator()
        let customEndpoint = EndpointConfiguration(
            displayName: "Custom OpenAI Endpoint",
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.test/v1",
            apiStyle: .responses,
            modelIdentifier: "low-cost-v1"
        )
        coordinator.upsertEndpointConfiguration(customEndpoint, apiKey: "sk-initial")

        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)

        var descriptor = ModelPickerDescriptor.resolve(from: coordinator)
        var row = try XCTUnwrap(descriptor.endpointRows.first { $0.id == customEndpoint.id })
        XCTAssertEqual(row.provenance.sentLabel, "Text + AX/OCR (+ROI Img)")
        XCTAssertTrue(row.effectiveSendStillImages)
        XCTAssertTrue(row.effectiveStructuredJSONMode)

        // 1. `[ Test Connection & Capabilities ]` triggers probe for exact endpoint UUID and renders probe result.
        interaction.testConnectionAndCapabilities(row)
        XCTAssertEqual(coordinator.probedEndpointIDs, [customEndpoint.id])

        let probeResult = ConnectionProbeResult(
            endpointID: customEndpoint.id,
            reachable: true,
            httpStatusCode: 200,
            detectedAcceptsStillImages: true,
            detectedStructuredOutput: .jsonSchema,
            latencyMs: 42
        )
        coordinator.latestConnectionProbeResults[customEndpoint.id] = probeResult

        descriptor = ModelPickerDescriptor.resolve(from: coordinator)
        row = try XCTUnwrap(descriptor.endpointRows.first { $0.id == customEndpoint.id })
        XCTAssertEqual(row.latestProbeResult, probeResult)

        // 2. Manual `Send Still Images (Vision)` and `Structured JSON Mode` switches persist overrides & update Provenance `Sent`.
        interaction.setSendStillImages(false, for: row)
        descriptor = ModelPickerDescriptor.resolve(from: coordinator)
        row = try XCTUnwrap(descriptor.endpointRows.first { $0.id == customEndpoint.id })
        XCTAssertFalse(row.effectiveSendStillImages)
        XCTAssertEqual(row.configuration.visionOverride, false)
        XCTAssertEqual(row.provenance.sentLabel, "Text + AX/OCR")

        interaction.setStructuredJSONMode(false, for: row)
        descriptor = ModelPickerDescriptor.resolve(from: coordinator)
        row = try XCTUnwrap(descriptor.endpointRows.first { $0.id == customEndpoint.id })
        XCTAssertFalse(row.effectiveStructuredJSONMode)
        XCTAssertEqual(row.configuration.structuredJSONOverride, false)

        // 3. Editing canonical origin (`https://api.example.test:443` -> `https://other.example.test:8443`) flags origin change and clears key when saved without new key.
        draftState.updateDraft(for: row.configuration) { draft in
            draft.baseURLString = "https://other.example.test:8443/v1"
        }
        XCTAssertTrue(draftState.draft(for: row.configuration).didCanonicalOriginChange)
        XCTAssertTrue(interaction.saveEditedEndpoint(for: row.configuration))
        XCTAssertEqual(coordinator.upsertedEndpoints.last?.config.canonicalOrigin?.originString, "https://other.example.test:8443")
        XCTAssertEqual(coordinator.upsertedEndpoints.last?.apiKey, "", "Origin edit without new key must signal empty key clear")

        // 4. Clearing stored API key explicitly passes empty key string; adding a new custom endpoint keeps selection passive.
        interaction.clearStoredAPIKey(for: row.configuration)
        XCTAssertEqual(coordinator.upsertedEndpoints.last?.apiKey, "")

        draftState.newCustomEndpointDraft = ModelPickerDraftState.EndpointFormDraft(
            displayName: "Secondary OpenAI-Compat",
            preset: .openAICompatibleCustom,
            baseURLString: "http://127.0.0.1:9090/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "cheap-model",
            apiKeyInput: "sk-local-9090"
        )
        let added = try XCTUnwrap(interaction.addCustomEndpointFromDraft())
        XCTAssertEqual(added.canonicalOrigin?.originString, "http://127.0.0.1:9090")
        XCTAssertEqual(coordinator.upsertedEndpoints.last?.apiKey, "sk-local-9090")
        XCTAssertEqual(coordinator.savedModelSelection, .appleFoundationModels, "Adding a custom endpoint must not auto-select it")

        // Mount full Tab 2 view with probe result and expanded editor to verify clean AppKit hosting layout.
        let controller = SkydiveSettingsWindowController(
            coordinator: coordinator,
            initialTab: .modelsAndAccounts,
            contentRect: NSRect(x: 100, y: 100, width: 780, height: 620)
        )
        defer { controller.closeSettings() }
        controller.viewState.modelPickerDraftState.expandedEditorEndpointID = customEndpoint.id
        controller.viewState.modelPickerDraftState.isNewCustomEndpointDrawerExpanded = true
        controller.settingsWindow.contentView?.layoutSubtreeIfNeeded()
        if let rootView = controller.settingsWindow.contentView {
            XCTAssertFalse(containsBlurEffectView(in: rootView))
        }
    }

    @MainActor
    func testTabs1Through4DescriptorsKeychain34018DisclosureClearInspectorAndEvalJSONLToggle() {
        let coordinator = RecordingSettingsSessionCoordinator()
        coordinator.turnInspectorEntries = [
            TurnInspectorEntry(
                turnID: UUID(),
                backendBrainLabel: "Apple FM -> This Mac",
                systemContractText: "Contract",
                activeCustomRules: [],
                activeCustomRuleCount: 0,
                userTranscript: "Step 1",
                candidateRowsSent: ["#e1 AXButton 'Step 1'"],
                imageAttached: false,
                promptTokens: 140
            )
        ]

        // Tab 1 (`Permissions & Readiness`)
        let tab1 = PermissionsSettingsTabDescriptor.resolve(from: coordinator)
        XCTAssertEqual(tab1.permissionRows.map(\.title), [
            "Screen Recording",
            "Accessibility",
            "Input Monitoring",
            "Microphone"
        ])
        XCTAssertEqual(tab1.recheckButtonLabel, "Re-check Readiness")
        XCTAssertTrue(
            tab1.permissionRows.first { $0.kind == .accessibility }?.guidanceNote
                .contains("System & App Protection Override") == true
        )
        XCTAssertTrue(
            tab1.permissionRows.first { $0.kind == .inputMonitoring }?.guidanceNote
                .contains("Esc×2") == true
        )
        XCTAssertEqual(tab1.speechLocaleRows.map(\.localeIdentifier), ["ja_JP", "en_US"])
        XCTAssertNil(tab1.speechLocaleRows.first { $0.localeIdentifier == "ja_JP" }?.installButtonLabel)
        XCTAssertEqual(
            tab1.speechLocaleRows.first { $0.localeIdentifier == "en_US" }?.installButtonLabel,
            "Install Speech Pack"
        )

        // Tab 2 (`Models & Accounts` — honest `-34018` Keychain disclosure in both pre-call and active fallback modes)
        let preCallTab2 = ModelsAccountsSettingsTabDescriptor.resolve(from: coordinator)
        XCTAssertFalse(preCallTab2.keychainDisclosure.isEphemeralFallbackActive)
        XCTAssertTrue(preCallTab2.keychainDisclosure.disclosureText.contains("-34018"))
        XCTAssertTrue(
            preCallTab2.keychainDisclosure.disclosureText.contains("Live Data Protection Keychain persistence is not claimed in M1")
        )

        coordinator.keychainPersistenceMode = .sessionEphemeralFallback(
            reason: "errSecMissingEntitlement (-34018)"
        )
        coordinator.lastQuotaOrLimitNotice = "Rate or plan quota limit reached (retry after 45s)."
        let activeFallbackTab2 = ModelsAccountsSettingsTabDescriptor.resolve(from: coordinator)
        XCTAssertTrue(activeFallbackTab2.keychainDisclosure.isEphemeralFallbackActive)
        XCTAssertEqual(activeFallbackTab2.keychainDisclosure.badgeLabel, "Session-Memory Only (-34018)")
        XCTAssertTrue(activeFallbackTab2.keychainDisclosure.disclosureText.contains("errSecMissingEntitlement (-34018)"))
        XCTAssertTrue(activeFallbackTab2.keychainDisclosure.disclosureText.contains("volatile process memory"))
        XCTAssertTrue(activeFallbackTab2.keychainDisclosure.disclosureText.contains("never written to disk"))
        XCTAssertEqual(
            activeFallbackTab2.quotaOrLimitSummary,
            "Rate or plan quota limit reached (retry after 45s)."
        )

        // Tab 3 (`Interaction & Speed`)
        coordinator.setActionSpeedProfile(.fast)
        coordinator.setInitialInputModalityPreference(.voice)
        coordinator.setSelectedSpeechLocale("en_US")
        coordinator.setTTSPreferences(
            voiceID: "com.apple.voice.compact.ja-JP.Kyoko",
            rate: 0.62,
            muted: true
        )
        let tab3 = InteractionSpeedSettingsTabDescriptor.resolve(from: coordinator)
        XCTAssertEqual(tab3.summonShortcut, .defaultControlSpace)
        XCTAssertEqual(tab3.summonShortcut.displayLabel, "⌃Space")
        XCTAssertEqual(tab3.actionSpeedProfile, .fast)
        XCTAssertEqual(tab3.initialInputModalityPreference, .voice)
        XCTAssertEqual(tab3.selectedSpeechLocale, "en_US")
        XCTAssertEqual(tab3.ttsVoiceIdentifier, "com.apple.voice.compact.ja-JP.Kyoko")
        XCTAssertEqual(tab3.ttsRate, 0.62, accuracy: 0.001)
        XCTAssertTrue(tab3.isTTSMuted)

        // Tab 4 (`Appearance & Privacy` — `Clear In-Memory Turn Inspector` & eval JSONL toggle)
        var tab4 = AppearancePrivacySettingsTabDescriptor.resolve(from: coordinator)
        XCTAssertEqual(tab4.bufferedTurnCount, 1)
        XCTAssertEqual(tab4.maxBufferedTurnCount, 5)
        XCTAssertEqual(tab4.clearTurnInspectorButtonLabel, "Clear In-Memory Turn Inspector")
        XCTAssertEqual(tab4.evalJSONLLoggingToggleLabel, "Local Eval JSONL Logging")
        XCTAssertFalse(tab4.isEvalJSONLLoggingEnabled)

        coordinator.clearTurnInspector()
        coordinator.setEvalJSONLLoggingEnabled(true)
        coordinator.setHUDSnapCorner(.topRight)
        coordinator.setAppearanceMode(.light)

        tab4 = AppearancePrivacySettingsTabDescriptor.resolve(from: coordinator)
        XCTAssertEqual(coordinator.clearTurnInspectorCount, 1)
        XCTAssertEqual(tab4.bufferedTurnCount, 0)
        XCTAssertTrue(tab4.isEvalJSONLLoggingEnabled)
        XCTAssertEqual(tab4.hudSnapCorner, .topRight)
        XCTAssertEqual(tab4.appearanceMode, .light)
    }

    @MainActor
    func testFiveTabSettingsBarExposesCmd1ThroughCmd5InExactDesignSection6_5Order() throws {
        let expectedOrder: [SettingsTabID] = [
            .permissionsAndReadiness,
            .modelsAndAccounts,
            .interactionAndSpeed,
            .customInstructions,
            .appearanceAndPrivacy
        ]
        XCTAssertEqual(SkydiveSettingsWindowController.availableTabs, expectedOrder)
        XCTAssertEqual(SkydiveSettingsRootView.allTabs, expectedOrder)
        XCTAssertEqual(SkydiveSettingsRootView.m1Tabs, expectedOrder)
        XCTAssertEqual(expectedOrder.map(\.title), [
            "Permissions & Readiness",
            "Models & Accounts",
            "Interaction & Speed",
            "Custom Instructions",
            "Appearance & Privacy"
        ])

        let coordinator = RecordingSettingsSessionCoordinator()
        let controller = SkydiveSettingsWindowController(
            coordinator: coordinator,
            initialTab: .permissionsAndReadiness,
            contentRect: NSRect(x: 120, y: 140, width: 780, height: 620)
        )
        defer { controller.closeSettings() }
        controller.showSettings(tab: .permissionsAndReadiness, makeKey: false)

        // Preserve draft text across Cmd+1..Cmd+5 tab switches.
        controller.viewState.customInstructionsDraftState.instructionTextInput = "Keep legend on top"

        let commandKeyCases: [(digit: Int, keyCode: UInt16, expectedTab: SettingsTabID, contentID: String)] = [
            (1, 18, .permissionsAndReadiness, "settings.tabContent.permissionsAndReadiness"),
            (2, 19, .modelsAndAccounts, "settings.tabContent.modelsAndAccounts"),
            (3, 20, .interactionAndSpeed, "settings.tabContent.interactionAndSpeed"),
            (4, 21, .customInstructions, "settings.tabContent.customInstructions"),
            (5, 23, .appearanceAndPrivacy, "settings.tabContent.appearanceAndPrivacy")
        ]

        for entry in commandKeyCases {
            XCTAssertEqual(SkydiveSettingsWindowController.tab(forCommandDigit: entry.digit), entry.expectedTab)
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [.command],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: controller.settingsWindow.windowNumber,
                    context: nil,
                    characters: "\(entry.digit)",
                    charactersIgnoringModifiers: "\(entry.digit)",
                    isARepeat: false,
                    keyCode: entry.keyCode
                )
            )
            XCTAssertTrue(controller.settingsWindow.performKeyEquivalent(with: event))
            XCTAssertEqual(controller.selectedTab, entry.expectedTab)

            let contentView = try XCTUnwrap(controller.settingsWindow.contentView)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            contentView.needsLayout = true
            contentView.layoutSubtreeIfNeeded()
            XCTAssertFalse(containsBlurEffectView(in: contentView))

            let ids = collectAXIdentifiers(in: contentView)
            for tab in expectedOrder {
                XCTAssertTrue(ids.contains("settings.tab.\(tab.rawValue)"), "Missing tab button for \(tab.rawValue)")
            }
            XCTAssertTrue(ids.contains(entry.contentID), "Missing tab content identifier \(entry.contentID)")
        }

        XCTAssertEqual(controller.viewState.customInstructionsDraftState.instructionTextInput, "Keep legend on top")
        XCTAssertNil(SkydiveSettingsWindowController.tab(forCommandDigit: 0))
        XCTAssertNil(SkydiveSettingsWindowController.tab(forCommandDigit: 6))
    }

    @MainActor
    func testPermissionsTabMicrophoneGrantButtonAndSpeechPackByteProgressLifecycle() throws {
        let coordinator = RecordingSettingsSessionCoordinator()
        coordinator.installedSpeechLocales = []
        coordinator.supportedSpeechLocales = ["ja_JP", "en_US"]
        coordinator.hasAudioInputDevice = true
        coordinator.microphoneAuthorizationStateOverride = .notDetermined
        coordinator.permissionStatuses[.microphone] = false
        coordinator.speechPackInstallProgressByLocale["ja_JP"] = SpeechLocaleInstallProgress(
            localeIdentifier: "ja_JP",
            phase: .downloading,
            completedBytes: 24_000_000,
            totalBytes: 48_000_000,
            fractionCompleted: 0.50
        )
        coordinator.speechPackInstallProgressByLocale["en_US"] = SpeechLocaleInstallProgress(
            localeIdentifier: "en_US",
            phase: .failed,
            errorDescription: "Network unavailable"
        )

        let descriptor = PermissionsSettingsTabDescriptor.resolve(from: coordinator)
        XCTAssertTrue(descriptor.showsGrantMicrophoneAccessButton)
        XCTAssertEqual(descriptor.grantMicrophoneAccessButtonLabel, "Grant Microphone Access")

        let jaRow = try XCTUnwrap(descriptor.speechLocaleRows.first { $0.localeIdentifier == "ja_JP" })
        XCTAssertTrue(jaRow.isInstalling)
        XCTAssertFalse(jaRow.isInstallButtonEnabled)
        XCTAssertEqual(jaRow.installProgressLabel, "Downloading (24.0 MB / 48.0 MB — 50%)")

        let enRow = try XCTUnwrap(descriptor.speechLocaleRows.first { $0.localeIdentifier == "en_US" })
        XCTAssertFalse(enRow.isInstalling)
        XCTAssertTrue(enRow.isInstallButtonEnabled)
        XCTAssertEqual(enRow.installProgressLabel, "Install Failed (Network unavailable)")

        let controller = SkydiveSettingsWindowController(
            coordinator: coordinator,
            initialTab: .permissionsAndReadiness,
            contentRect: NSRect(x: 120, y: 140, width: 780, height: 620)
        )
        defer { controller.closeSettings() }
        controller.showSettings(tab: .permissionsAndReadiness, makeKey: false)
        let contentView = try XCTUnwrap(controller.settingsWindow.contentView)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        contentView.needsLayout = true
        contentView.layoutSubtreeIfNeeded()

        let ids = collectAXIdentifiers(in: contentView)
        XCTAssertTrue(ids.contains("settings.permissions.grantMicrophoneAccess"))
        XCTAssertTrue(ids.contains("settings.permissions.installSpeechPack.ja_JP"))
        XCTAssertTrue(ids.contains("settings.permissions.installProgress.ja_JP"))
        XCTAssertTrue(ids.contains("settings.permissions.installSpeechPack.en_US"))
        XCTAssertTrue(ids.contains("settings.permissions.installProgress.en_US"))
    }

    @MainActor
    func testR28B6StaleExternalRouteAckDoesNotApproveEditedOriginOrModelTag() async throws {
        struct R28UIPerception: PerceptionCapturing {
            func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
                ObservationSnapshot(
                    epoch: epoch,
                    capturedAtContinuousTicks: 0,
                    frontmostBundleID: "com.example.test",
                    frontmostAppName: "Test",
                    windowTitle: "Window",
                    candidates: []
                )
            }
        }
        actor R28UIMotor: MotorExecuting {
            func execute(action: ActionSpec, candidate: CandidateElement?, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func executeResolved(action: ActionSpec, candidate: CandidateElement?, targetContext: MotorTargetContext, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func setComposerMotorHold(_ isHeld: Bool) async {}
            func runScriptedOpenLoopPlan(targetsQuartzPt: [CGPoint], candidates: [CandidateElement?], snapshotEpoch: UInt64, speedProfile: ActionSpeedProfile, abortToken: AbortToken, onStepEmitted: @Sendable (MotorDispatchRecord) -> Void) async -> [MotorDispatchRecord] { [] }
            func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
        }
        struct R28UIBackend: ModelBackend {
            let id: BackendID = .appleFoundationModels
            let latencyClass: BackendLatencyClass = .classBLocalOrFM
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(acceptsText: true, acceptsStillImages: true, structuredOutput: .generable, supportsStreaming: true, contextWindowTokens: 4096, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge { .appleFoundationModelsDefault }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func cancelActiveTurn() async {}
        }
        struct R28UIPermissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }

        let endpoint = EndpointConfiguration(
            id: UUID(),
            displayName: "Ollama Remote",
            preset: .ollama,
            baseURLString: "http://192.168.100.10:11434/v1",
            modelIdentifier: "llama3.2:latest",
            externalRouteAcknowledged: false
        )
        let store = InMemoryProviderConfigurationStore(
            initialSelection: .appleFoundationModels,
            initialEndpoints: [endpoint]
        )
        let coordinator = SessionCoordinator(
            perception: R28UIPerception(),
            backend: R28UIBackend(),
            motorExecutor: R28UIMotor(),
            permissionChecker: R28UIPermissions(),
            configurationStore: store
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        let initialDescriptor = ModelPickerDescriptor.resolve(from: uiStore)
        let staleRow = try XCTUnwrap(initialDescriptor.endpointRows.first { $0.configuration.id == endpoint.id })

        var edited = endpoint
        edited.baseURLString = "http://192.168.100.99:11434/v1"
        edited.modelIdentifier = "qwen3-coder:480b-cloud"
        edited.externalRouteAcknowledged = false
        uiStore.upsertEndpointConfiguration(edited, apiKey: nil)
        await uiStore.flushCommands()

        let interaction = ModelPickerInteractionController(
            coordinator: uiStore,
            draftState: ModelPickerDraftState()
        )
        interaction.acknowledgeExternalOllamaRoute(staleRow)
        XCTAssertEqual(
            uiStore.endpointConfigurations.first(where: { $0.id == endpoint.id })?.externalRouteAcknowledged,
            false,
            "Optimistic UI toggle must reject stale route fingerprint"
        )
        await uiStore.flushCommands()
        XCTAssertEqual(
            uiStore.endpointConfigurations.first(where: { $0.id == endpoint.id })?.externalRouteAcknowledged,
            false
        )
        let coordEndpointsAfterStale = await coordinator.currentEndpointConfigurations()
        XCTAssertEqual(
            coordEndpointsAfterStale.first(where: { $0.id == endpoint.id })?.externalRouteAcknowledged,
            false
        )

        let freshDescriptor = ModelPickerDescriptor.resolve(from: uiStore)
        let freshRow = try XCTUnwrap(freshDescriptor.endpointRows.first { $0.configuration.id == endpoint.id })
        interaction.acknowledgeExternalOllamaRoute(freshRow)
        await uiStore.flushCommands()
        XCTAssertEqual(
            uiStore.endpointConfigurations.first(where: { $0.id == endpoint.id })?.externalRouteAcknowledged,
            true
        )
        let coordEndpointsAfterFresh = await coordinator.currentEndpointConfigurations()
        XCTAssertEqual(
            coordEndpointsAfterFresh.first(where: { $0.id == endpoint.id })?.externalRouteAcknowledged,
            true
        )
    }

    @MainActor
    func testR29B4ExternalRouteAckBypassPathsAllRejected() async throws {
        struct R29UIPerception: PerceptionCapturing {
            func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
                ObservationSnapshot(
                    epoch: epoch,
                    capturedAtContinuousTicks: 0,
                    frontmostBundleID: "com.example.test",
                    frontmostAppName: "Test",
                    windowTitle: "Window",
                    candidates: []
                )
            }
        }
        actor R29UIMotor: MotorExecuting {
            func execute(action: ActionSpec, candidate: CandidateElement?, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func executeResolved(action: ActionSpec, candidate: CandidateElement?, targetContext: MotorTargetContext, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func setComposerMotorHold(_ isHeld: Bool) async {}
            func runScriptedOpenLoopPlan(targetsQuartzPt: [CGPoint], candidates: [CandidateElement?], snapshotEpoch: UInt64, speedProfile: ActionSpeedProfile, abortToken: AbortToken, onStepEmitted: @Sendable (MotorDispatchRecord) -> Void) async -> [MotorDispatchRecord] { [] }
            func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
        }
        struct R29UIBackend: ModelBackend {
            let id: BackendID = .appleFoundationModels
            let latencyClass: BackendLatencyClass = .classBLocalOrFM
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(acceptsText: true, acceptsStillImages: true, structuredOutput: .generable, supportsStreaming: true, contextWindowTokens: 4096, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge { .appleFoundationModelsDefault }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func cancelActiveTurn() async {}
        }
        struct R29UIPermissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }

        // (a) Stale unsaved passive Ollama preset row does NOT overwrite newer saved config for same preset UUID.
        do {
            let coordinator = SessionCoordinator(
                perception: R29UIPerception(),
                backend: R29UIBackend(),
                motorExecutor: R29UIMotor(),
                permissionChecker: R29UIPermissions(),
                configurationStore: InMemoryProviderConfigurationStore()
            )
            let uiStore = SessionUIStore(coordinator: coordinator)
            await uiStore.flushCommands()

            let passiveDescriptor = ModelPickerDescriptor.resolve(from: uiStore)
            let stalePassiveOllamaRow = try XCTUnwrap(
                passiveDescriptor.endpointRows.first { $0.configuration.preset == .ollama }
            )
            XCTAssertFalse(stalePassiveOllamaRow.isConfiguredInStore)
            XCTAssertEqual(stalePassiveOllamaRow.id, ModelPickerDescriptor.passiveOllamaTemplateID)

            // Save newer config directly on coordinator with the same passive preset UUID before UI projection syncs.
            let newerSaved = EndpointConfiguration(
                id: ModelPickerDescriptor.passiveOllamaTemplateID,
                displayName: "Newer Cloud Ollama",
                preset: .ollama,
                baseURLString: "http://192.168.120.5:11434/v1",
                modelIdentifier: "qwen3-coder:480b-cloud",
                externalRouteAcknowledged: false
            )
            await coordinator.upsertEndpointConfiguration(newerSaved, apiKey: nil)

            let interaction = ModelPickerInteractionController(
                coordinator: uiStore,
                draftState: ModelPickerDraftState()
            )
            interaction.acknowledgeExternalOllamaRoute(stalePassiveOllamaRow)
            await uiStore.flushCommands()

            let coordEndpointsAfterStale = await coordinator.currentEndpointConfigurations()
            let coordAfterStale = try XCTUnwrap(
                coordEndpointsAfterStale.first { $0.id == newerSaved.id }
            )
            XCTAssertEqual(coordAfterStale.baseURLString, "http://192.168.120.5:11434/v1")
            XCTAssertEqual(coordAfterStale.modelIdentifier, "qwen3-coder:480b-cloud")
            XCTAssertFalse(coordAfterStale.externalRouteAcknowledged)
            let uiAfterStale = try XCTUnwrap(
                uiStore.endpointConfigurations.first { $0.id == newerSaved.id }
            )
            XCTAssertEqual(uiAfterStale.modelIdentifier, "qwen3-coder:480b-cloud")
            XCTAssertFalse(uiAfterStale.externalRouteAcknowledged)

            // Also verify when newer config IS already in uiStore and stale unsaved row is passed.
            interaction.acknowledgeExternalOllamaRoute(stalePassiveOllamaRow)
            await uiStore.flushCommands()
            let uiAfterSecondStale = try XCTUnwrap(
                uiStore.endpointConfigurations.first { $0.id == newerSaved.id }
            )
            XCTAssertEqual(uiAfterSecondStale.modelIdentifier, "qwen3-coder:480b-cloud")
            XCTAssertFalse(uiAfterSecondStale.externalRouteAcknowledged)
        }

        // (b) Partial fingerprints rejected optimistically on SessionUIStore and authoritatively on SessionCoordinator.
        // (c) Ordinary upsertEndpointConfiguration cannot grant externalRouteAcknowledged = true on new, unacknowledged, or route-changed Ollama.
        do {
            let ep = EndpointConfiguration(
                id: UUID(),
                displayName: "Ollama Partial",
                preset: .ollama,
                baseURLString: "http://192.168.121.10:11434/v1",
                modelIdentifier: "llama3.2:latest",
                externalRouteAcknowledged: true
            )
            let coordinator = SessionCoordinator(
                perception: R29UIPerception(),
                backend: R29UIBackend(),
                motorExecutor: R29UIMotor(),
                permissionChecker: R29UIPermissions(),
                configurationStore: InMemoryProviderConfigurationStore()
            )
            let uiStore = SessionUIStore(coordinator: coordinator)
            await uiStore.flushCommands()

            // New Ollama upsert attempting externalRouteAcknowledged = true is sanitized to false.
            uiStore.upsertEndpointConfiguration(ep, apiKey: nil)
            XCTAssertEqual(
                uiStore.endpointConfigurations.first(where: { $0.id == ep.id })?.externalRouteAcknowledged,
                false
            )
            await uiStore.flushCommands()
            XCTAssertEqual(
                uiStore.endpointConfigurations.first(where: { $0.id == ep.id })?.externalRouteAcknowledged,
                false
            )

            // Existing unacknowledged Ollama upsert attempting externalRouteAcknowledged = true stays false.
            uiStore.upsertEndpointConfiguration(ep, apiKey: nil)
            XCTAssertEqual(
                uiStore.endpointConfigurations.first(where: { $0.id == ep.id })?.externalRouteAcknowledged,
                false
            )
            await uiStore.flushCommands()
            XCTAssertEqual(
                uiStore.endpointConfigurations.first(where: { $0.id == ep.id })?.externalRouteAcknowledged,
                false
            )

            // Nil, nil-origin, wrong-origin, wrong-path, wrong-apiStyle, wrong-model, and wrong-preset routes are rejected.
            let nilOriginRoute = OllamaRouteDescriptor(
                preset: ep.preset,
                baseURLString: "not-a-url",
                canonicalOrigin: nil,
                modelIdentifier: ep.modelIdentifier,
                apiStyle: ep.apiStyle
            )
            let wrongOriginRoute = OllamaRouteDescriptor(
                preset: ep.preset,
                baseURLString: "http://192.168.122.99:11434/v1",
                canonicalOrigin: CanonicalOrigin(urlString: "http://192.168.122.99:11434/v1"),
                modelIdentifier: ep.modelIdentifier,
                apiStyle: ep.apiStyle
            )
            let wrongPathRoute = OllamaRouteDescriptor(
                preset: ep.preset,
                baseURLString: ep.baseURLString + "/relay",
                canonicalOrigin: ep.canonicalOrigin,
                modelIdentifier: ep.modelIdentifier,
                apiStyle: ep.apiStyle
            )
            let wrongStyleRoute = OllamaRouteDescriptor(
                preset: ep.preset,
                baseURLString: ep.baseURLString,
                canonicalOrigin: ep.canonicalOrigin,
                modelIdentifier: ep.modelIdentifier,
                apiStyle: ep.apiStyle == .chatCompletions ? .responses : .chatCompletions
            )
            let wrongModelRoute = OllamaRouteDescriptor(
                preset: ep.preset,
                baseURLString: ep.baseURLString,
                canonicalOrigin: ep.canonicalOrigin,
                modelIdentifier: "other-model",
                apiStyle: ep.apiStyle
            )
            let wrongPresetRoute = OllamaRouteDescriptor(
                preset: .openAICompatibleCustom,
                baseURLString: ep.baseURLString,
                canonicalOrigin: ep.canonicalOrigin,
                modelIdentifier: ep.modelIdentifier,
                apiStyle: ep.apiStyle
            )
            for rejectedRoute in [nil, nilOriginRoute, wrongOriginRoute, wrongPathRoute, wrongStyleRoute, wrongModelRoute, wrongPresetRoute] {
                uiStore.acknowledgeExternalRoute(for: ep.id, expectedRoute: rejectedRoute)
                XCTAssertEqual(
                    uiStore.endpointConfigurations.first(where: { $0.id == ep.id })?.externalRouteAcknowledged,
                    false
                )
            }
            await uiStore.flushCommands()
            let coordAfterRejected = await coordinator.currentEndpointConfigurations().first(where: { $0.id == ep.id })
            XCTAssertEqual(coordAfterRejected?.externalRouteAcknowledged, false)

            // Exact matching OllamaRouteDescriptor succeeds; route change with externalRouteAcknowledged = true resets to false.
            uiStore.acknowledgeExternalRoute(
                for: ep.id,
                expectedRoute: OllamaRouteDescriptor(endpoint: ep)
            )
            await uiStore.flushCommands()
            let coordAfterMatch = await coordinator.currentEndpointConfigurations().first(where: { $0.id == ep.id })
            XCTAssertEqual(coordAfterMatch?.externalRouteAcknowledged, true)

            var editedRoute = try XCTUnwrap(coordAfterMatch)
            editedRoute.modelIdentifier = "qwen3-coder:480b-cloud"
            editedRoute.externalRouteAcknowledged = true
            uiStore.upsertEndpointConfiguration(editedRoute, apiKey: nil)
            XCTAssertEqual(
                uiStore.endpointConfigurations.first(where: { $0.id == ep.id })?.externalRouteAcknowledged,
                false
            )
            await uiStore.flushCommands()
            let coordAfterRouteEdit = await coordinator.currentEndpointConfigurations().first(where: { $0.id == ep.id })
            XCTAssertEqual(coordAfterRouteEdit?.externalRouteAcknowledged, false)
        }

        // (d) SessionCoordinating default extension rejects mismatched/nil routes and accepts exact OllamaRouteDescriptor.
        do {
            let recording = RecordingSettingsSessionCoordinator()
            let ep = EndpointConfiguration(
                id: UUID(),
                displayName: "Ollama Ext",
                preset: .ollama,
                baseURLString: "http://192.168.122.10:11434/v1",
                modelIdentifier: "llama3.2:latest",
                externalRouteAcknowledged: false
            )
            recording.endpointConfigurations = [ep]
            let otherOrigin = try XCTUnwrap(CanonicalOrigin(urlString: "http://192.168.122.99:11434/v1"))

            let anyCoord: any SessionCoordinating = recording
            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: nil)
            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: OllamaRouteDescriptor(preset: ep.preset, baseURLString: "bad", canonicalOrigin: nil, modelIdentifier: ep.modelIdentifier, apiStyle: ep.apiStyle))
            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: OllamaRouteDescriptor(preset: ep.preset, baseURLString: "http://192.168.122.99:11434/v1", canonicalOrigin: otherOrigin, modelIdentifier: ep.modelIdentifier, apiStyle: ep.apiStyle))
            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: OllamaRouteDescriptor(preset: ep.preset, baseURLString: "http://192.168.122.10:11434/relay/v1", canonicalOrigin: ep.canonicalOrigin, modelIdentifier: ep.modelIdentifier, apiStyle: ep.apiStyle))
            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: OllamaRouteDescriptor(preset: ep.preset, baseURLString: ep.baseURLString, canonicalOrigin: ep.canonicalOrigin, modelIdentifier: ep.modelIdentifier, apiStyle: ep.apiStyle == .chatCompletions ? .responses : .chatCompletions))
            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: OllamaRouteDescriptor(preset: ep.preset, baseURLString: ep.baseURLString, canonicalOrigin: ep.canonicalOrigin, modelIdentifier: "other-model", apiStyle: ep.apiStyle))
            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: OllamaRouteDescriptor(preset: .openAICompatibleCustom, baseURLString: ep.baseURLString, canonicalOrigin: ep.canonicalOrigin, modelIdentifier: ep.modelIdentifier, apiStyle: ep.apiStyle))
            XCTAssertTrue(recording.acknowledgedEndpointIDs.isEmpty)
            XCTAssertFalse(recording.endpointConfigurations[0].externalRouteAcknowledged)

            anyCoord.acknowledgeExternalRoute(for: ep.id, expectedRoute: OllamaRouteDescriptor(endpoint: ep))
            XCTAssertEqual(recording.acknowledgedEndpointIDs, [ep.id])
            XCTAssertTrue(recording.endpointConfigurations[0].externalRouteAcknowledged)
        }
    }

    @MainActor
    func testR30B6StalePassivePresetTogglePreservesNewerSavedRouteAndOriginAPIKey() async throws {
        struct R30B6Perception: PerceptionCapturing {
            func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
                ObservationSnapshot(
                    epoch: epoch,
                    capturedAtContinuousTicks: 0,
                    frontmostBundleID: "com.example.test",
                    frontmostAppName: "Test",
                    windowTitle: "Window",
                    candidates: []
                )
            }
        }
        actor R30B6Motor: MotorExecuting {
            func execute(action: ActionSpec, candidate: CandidateElement?, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func executeResolved(action: ActionSpec, candidate: CandidateElement?, targetContext: MotorTargetContext, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func setComposerMotorHold(_ isHeld: Bool) async {}
            func runScriptedOpenLoopPlan(targetsQuartzPt: [CGPoint], candidates: [CandidateElement?], snapshotEpoch: UInt64, speedProfile: ActionSpeedProfile, abortToken: AbortToken, onStepEmitted: @Sendable (MotorDispatchRecord) -> Void) async -> [MotorDispatchRecord] { [] }
            func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
        }
        struct R30B6Backend: ModelBackend {
            let id: BackendID = .appleFoundationModels
            let latencyClass: BackendLatencyClass = .classBLocalOrFM
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(acceptsText: true, acceptsStillImages: true, structuredOutput: .generable, supportsStreaming: true, contextWindowTokens: 4096, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge { .appleFoundationModelsDefault }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func cancelActiveTurn() async {}
        }
        struct R30B6Permissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }
        actor R30B6KeyBuilder: ModelBackendBuilding {
            private var storedKeys: [String: String] = [:]
            func key(for origin: String) -> String? { storedKeys[origin] }
            private static func originKey(_ url: URL) -> String {
                CanonicalOrigin(urlString: url.absoluteString)?.originString ?? url.absoluteString
            }
            func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend { R30B6Backend() }
            func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
                if let apiKey { storedKeys[Self.originKey(originURL)] = apiKey }
                return .systemDataProtectionKeychain
            }
            func clearAPIKey(for originURL: URL) async throws {
                storedKeys.removeValue(forKey: Self.originKey(originURL))
            }
            func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
        }

        let keyBuilder = R30B6KeyBuilder()
        let coordinator = SessionCoordinator(
            perception: R30B6Perception(),
            backend: R30B6Backend(),
            motorExecutor: R30B6Motor(),
            permissionChecker: R30B6Permissions(),
            configurationStore: InMemoryProviderConfigurationStore(),
            backendBuilder: keyBuilder
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        let passiveDescriptor = ModelPickerDescriptor.resolve(from: uiStore)
        let stalePassiveOllamaRow = try XCTUnwrap(
            passiveDescriptor.endpointRows.first { $0.configuration.preset == .ollama }
        )
        XCTAssertFalse(stalePassiveOllamaRow.isConfiguredInStore)
        XCTAssertEqual(stalePassiveOllamaRow.id, ModelPickerDescriptor.passiveOllamaTemplateID)

        // Save newer route + API key + acknowledgement under the passive preset UUID before UI toggles capabilities.
        let newerOrigin = "http://192.168.140.55:11434"
        let newerSaved = EndpointConfiguration(
            id: ModelPickerDescriptor.passiveOllamaTemplateID,
            displayName: "Newer Remote Ollama",
            preset: .ollama,
            baseURLString: "\(newerOrigin)/v1",
            modelIdentifier: "qwen3-coder:480b-cloud",
            visionOverride: nil,
            structuredJSONOverride: nil,
            externalRouteAcknowledged: false
        )
        await coordinator.upsertEndpointConfiguration(newerSaved, apiKey: "sk-r30b6-secret")
        await coordinator.acknowledgeExternalRoute(
            for: newerSaved.id,
            expectedRoute: OllamaRouteDescriptor(endpoint: newerSaved)
        )

        // Stale passive preset row toggles Vision and JSON via ModelPickerInteractionController.
        let interaction = ModelPickerInteractionController(
            coordinator: uiStore,
            draftState: ModelPickerDraftState()
        )
        interaction.setSendStillImages(false, for: stalePassiveOllamaRow)
        interaction.setStructuredJSONMode(false, for: stalePassiveOllamaRow)
        // Immediate optimistic UI state before flushing coordinator commands.
        let optimisticRow = try XCTUnwrap(uiStore.endpointConfigurations.first { $0.id == newerSaved.id })
        XCTAssertEqual(optimisticRow.visionOverride, false)
        XCTAssertEqual(optimisticRow.structuredJSONOverride, false)

        await uiStore.flushCommands()

        let uiConverged = try XCTUnwrap(uiStore.endpointConfigurations.first { $0.id == newerSaved.id })
        let coordEndpoints = await coordinator.currentEndpointConfigurations()
        let savedAfter = try XCTUnwrap(coordEndpoints.first { $0.id == newerSaved.id })
        let storedKeyAfter = await keyBuilder.key(for: newerOrigin)

        XCTAssertEqual(uiConverged.displayName, "Newer Remote Ollama")
        XCTAssertEqual(uiConverged.baseURLString, "\(newerOrigin)/v1")
        XCTAssertEqual(uiConverged.modelIdentifier, "qwen3-coder:480b-cloud")
        XCTAssertTrue(uiConverged.externalRouteAcknowledged)
        XCTAssertEqual(uiConverged.visionOverride, false)
        XCTAssertEqual(uiConverged.structuredJSONOverride, false)

        XCTAssertEqual(savedAfter.displayName, "Newer Remote Ollama")
        XCTAssertEqual(savedAfter.baseURLString, "\(newerOrigin)/v1")
        XCTAssertEqual(savedAfter.modelIdentifier, "qwen3-coder:480b-cloud")
        XCTAssertTrue(savedAfter.externalRouteAcknowledged)
        XCTAssertEqual(savedAfter.visionOverride, false)
        XCTAssertEqual(savedAfter.structuredJSONOverride, false)
        XCTAssertEqual(storedKeyAfter, "sk-r30b6-secret")
    }

    @MainActor
    func testR31B5CapabilityOverrideInsertAcquiresOriginLockAgainstConcurrentOrphanClear() async throws {
        actor R31B5PauseGate {
            private var entered = false
            private var released = false
            private var enteredWaiters: [CheckedContinuation<Bool, Never>] = []
            private var resumeCont: CheckedContinuation<Void, Never>?
            func enterAndWait() async {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                waiters.forEach { $0.resume(returning: true) }
                if released { return }
                await withCheckedContinuation { cont in
                    if released { cont.resume() } else { resumeCont = cont }
                }
            }
            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                return await withCheckedContinuation { cont in
                    if entered {
                        cont.resume(returning: true)
                    } else {
                        enteredWaiters.append(cont)
                        Task {
                            try? await Task.sleep(for: timeout)
                            await self.expireWaiters()
                        }
                    }
                }
            }
            private func expireWaiters() {
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                waiters.forEach { $0.resume(returning: false) }
            }
            func release() {
                released = true
                let cont = resumeCont
                resumeCont = nil
                cont?.resume()
            }
        }
        struct R31B5Backend: ModelBackend {
            let id: BackendID = .appleFoundationModels
            let latencyClass: BackendLatencyClass = .classBLocalOrFM
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(acceptsText: true, acceptsStillImages: true, structuredOutput: .generable, supportsStreaming: true, contextWindowTokens: 4096, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge { .appleFoundationModelsDefault }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func cancelActiveTurn() async {}
        }
        struct R31B5Permissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }
        actor R31B5KeyBuilder: ModelBackendBuilding {
            private var storedKeys: [String: String] = [:]
            private var clearHooksByOrigin: [String: @Sendable () async -> Void] = [:]
            private(set) var clearCompletedOrigins: [String] = []
            func seedKey(_ key: String, for origin: String) { storedKeys[origin] = key }
            func setClearHook(for origin: String, _ hook: @escaping @Sendable () async -> Void) { clearHooksByOrigin[origin] = hook }
            private static func originKey(_ url: URL) -> String {
                CanonicalOrigin(urlString: url.absoluteString)?.originString ?? url.absoluteString
            }
            func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend { R31B5Backend() }
            func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
                if let apiKey { storedKeys[Self.originKey(originURL)] = apiKey }
                return .systemDataProtectionKeychain
            }
            func clearAPIKey(for originURL: URL) async throws {
                let key = Self.originKey(originURL)
                if let hook = clearHooksByOrigin.removeValue(forKey: key) {
                    await hook()
                }
                storedKeys.removeValue(forKey: key)
                clearCompletedOrigins.append(key)
            }
            func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
            func key(for origin: String) -> String? { storedKeys[origin] }
        }
        actor R31B5SpeechAssets: SpeechAssetManaging {
            func supportedLocales() async -> Set<String> { ["ja_JP"] }
            func installedLocales() async -> Set<String> { ["ja_JP"] }
            func requestInstall(locale: String) async throws {}
        }

        let originO = "https://r31b5-old.example.test"
        let originO2 = "https://r31b5-new.example.test"
        let epA = EndpointConfiguration(id: UUID(), displayName: "A", preset: .openAICompatibleCustom, baseURLString: "\(originO)/v1", modelIdentifier: "m-a", externalRouteAcknowledged: true)
        let epB = EndpointConfiguration(id: UUID(), displayName: "B Preset", preset: .openAICompatibleCustom, baseURLString: "\(originO)/v1", modelIdentifier: "m-b", externalRouteAcknowledged: true)
        let store = InMemoryProviderConfigurationStore(initialSelection: .appleFoundationModels, initialEndpoints: [epA])
        let builder = R31B5KeyBuilder()
        await builder.seedKey("sk-r31b5-origin-o", for: "\(originO):443")
        let controller = ModelSwitchController(configurationStore: store, backendBuilder: builder)
        let readiness = SystemReadinessController(
            permissionMonitor: PermissionMonitor(checker: R31B5Permissions()),
            speechAssets: R31B5SpeechAssets(),
            availabilityProvider: nil,
            ollamaClassifier: FailClosedOllamaTagClassifier()
        )
        _ = await controller.restoreInitialSelection(readinessController: readiness)

        let clearGate = R31B5PauseGate()
        await builder.setClearHook(for: "\(originO):443") { await clearGate.enterAndWait() }
        var movedA = epA
        movedA.baseURLString = "\(originO2)/v1"

        let moveTask = Task {
            await controller.upsertEndpointConfiguration(movedA, apiKey: nil, readinessController: readiness, operationSequence: 1)
        }
        let enteredClear = await clearGate.waitUntilEntered(timeout: .seconds(2))
        XCTAssertTrue(enteredClear)

        let contentionGate = R31B5PauseGate()
        await controller.setOnOriginLockContentionForTesting { origin in
            if origin == "\(originO):443" {
                Task { await contentionGate.enterAndWait() }
            }
        }
        let insertBTask = Task {
            await controller.updateEndpointCapabilityOverrides(
                for: epB.id,
                fallbackConfiguration: epB,
                visionOverride: false,
                structuredJSONOverride: nil,
                readinessController: readiness,
                operationSequence: 2
            )
        }
        let contended = await contentionGate.waitUntilEntered(timeout: .seconds(2))
        XCTAssertTrue(contended)
        let epBWhileLocked = await controller.endpoints.first(where: { $0.id == epB.id })
        XCTAssertNil(epBWhileLocked)

        await contentionGate.release()
        await controller.setOnOriginLockContentionForTesting(nil)
        await clearGate.release()

        let moveOutcome = await Self.awaitUITaskCompletion(moveTask, timeout: .seconds(2))
        let insertOutcome = await Self.awaitUITaskCompletion(insertBTask, timeout: .seconds(2))
        XCTAssertNotNil(moveOutcome)
        XCTAssertNotNil(insertOutcome)
        let unwrappedMoveOutcome = try XCTUnwrap(moveOutcome)
        let unwrappedInsertOutcome = try XCTUnwrap(insertOutcome)
        let clearedOrigins = await builder.clearCompletedOrigins
        let keyOAfter = await builder.key(for: "\(originO):443")
        let finalA = await controller.endpoints.first(where: { $0.id == epA.id })
        let finalB = await controller.endpoints.first(where: { $0.id == epB.id })

        XCTAssertTrue(unwrappedMoveOutcome.didClearPreviousOriginKey)
        XCTAssertEqual(clearedOrigins, ["\(originO):443"])
        XCTAssertNil(keyOAfter)
        XCTAssertEqual(finalA?.baseURLString, "\(originO2)/v1")
        XCTAssertEqual(finalB?.baseURLString, "\(originO)/v1")
        XCTAssertEqual(finalB?.visionOverride, false)
        XCTAssertEqual(unwrappedInsertOutcome.updatedConfiguration.id, epB.id)
    }

    @MainActor
    func testR35B1ModelPickerAckRejectsStalePathOrAPIStyleAndAcceptsExactRoute() async throws {
        struct R35UIStubPerception: PerceptionCapturing {
            func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
                ObservationSnapshot(
                    epoch: epoch,
                    capturedAtContinuousTicks: 0,
                    frontmostBundleID: "com.example.test",
                    frontmostAppName: "Test",
                    windowTitle: "Window",
                    candidates: []
                )
            }
        }
        actor R35UIStubMotor: MotorExecuting {
            func execute(action: ActionSpec, candidate: CandidateElement?, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func executeResolved(action: ActionSpec, candidate: CandidateElement?, targetContext: MotorTargetContext, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func setComposerMotorHold(_ isHeld: Bool) async {}
            func runScriptedOpenLoopPlan(targetsQuartzPt: [CGPoint], candidates: [CandidateElement?], snapshotEpoch: UInt64, speedProfile: ActionSpeedProfile, abortToken: AbortToken, onStepEmitted: @Sendable (MotorDispatchRecord) -> Void) async -> [MotorDispatchRecord] { [] }
            func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
        }
        struct R35UIStubBackend: ModelBackend {
            let id: BackendID = .appleFoundationModels
            let latencyClass: BackendLatencyClass = .classBLocalOrFM
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(acceptsText: true, acceptsStillImages: true, structuredOutput: .generable, supportsStreaming: true, contextWindowTokens: 4096, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge { .appleFoundationModelsDefault }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func cancelActiveTurn() async {}
        }
        struct R35UIStubPermissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }
        actor R35UIStubSpeechAssets: SpeechAssetManaging {
            func supportedLocales() async -> Set<String> { ["ja_JP"] }
            func installedLocales() async -> Set<String> { ["ja_JP"] }
            func requestInstall(locale: String) async throws {}
        }
        actor R35UIStubBuilder: ModelBackendBuilding {
            func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend { R35UIStubBackend() }
            func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode { .systemDataProtectionKeychain }
            func clearAPIKey(for originURL: URL) async throws {}
            func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
        }
        struct R35UIStubClassifier: OllamaLocalityClassifying {
            func classify(baseURL: URL, modelTag: String) async -> OllamaLocalityStatus {
                .externalUnverifiedRoute(reason: "r35b1-ui")
            }
        }

        let epID = UUID()
        let localChat = EndpointConfiguration(
            id: epID,
            displayName: "Ollama Local Chat",
            preset: .ollama,
            baseURLString: "http://127.0.0.1:11434/local/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "qwen2.5-vl:7b",
            externalRouteAcknowledged: false
        )
        var relayChat = localChat
        relayChat.baseURLString = "http://127.0.0.1:11434/relay/v1"
        var localResponses = localChat
        localResponses.apiStyle = .responses

        // Part A: RecordingSettingsSessionCoordinator (default SessionCoordinating extension).
        do {
            let recording = RecordingSettingsSessionCoordinator()
            recording.endpointConfigurations = [localChat]
            recording.ollamaLocalityStatuses = [epID: .externalUnverifiedRoute(reason: "r35b1-ui")]
            let staleRow = try XCTUnwrap(ModelPickerDescriptor.resolve(from: recording).endpointRows.first(where: { $0.id == epID }))
            let draftState = ModelPickerDraftState()
            let interaction = ModelPickerInteractionController(coordinator: recording, draftState: draftState)

            // Reject when coordinator changed path to /relay/v1.
            recording.endpointConfigurations = [relayChat]
            interaction.acknowledgeExternalOllamaRoute(staleRow)
            XCTAssertTrue(recording.acknowledgedEndpointIDs.isEmpty)
            XCTAssertFalse(recording.endpointConfigurations[0].externalRouteAcknowledged)

            // Reject when coordinator changed apiStyle to .responses.
            recording.endpointConfigurations = [localResponses]
            interaction.acknowledgeExternalOllamaRoute(staleRow)
            XCTAssertTrue(recording.acknowledgedEndpointIDs.isEmpty)
            XCTAssertFalse(recording.endpointConfigurations[0].externalRouteAcknowledged)

            // Accept when exact OllamaRouteDescriptor matches.
            recording.endpointConfigurations = [localChat]
            interaction.acknowledgeExternalOllamaRoute(staleRow)
            XCTAssertEqual(recording.acknowledgedEndpointIDs, [epID])
            XCTAssertTrue(recording.endpointConfigurations[0].externalRouteAcknowledged)

            // saveEditedEndpoint changing apiStyle resets externalRouteAcknowledged to false.
            let ackedConfig = recording.endpointConfigurations[0]
            draftState.updateDraft(for: ackedConfig) { $0.apiStyle = .responses }
            XCTAssertTrue(interaction.saveEditedEndpoint(for: ackedConfig))
            XCTAssertEqual(recording.upsertedEndpoints.last?.config.apiStyle, .responses)
            XCTAssertEqual(recording.upsertedEndpoints.last?.config.externalRouteAcknowledged, false)
        }

        // Part B: SessionUIStore + SessionCoordinator.
        do {
            let coordinator = SessionCoordinator(
                perception: R35UIStubPerception(),
                backend: R35UIStubBackend(),
                motorExecutor: R35UIStubMotor(),
                permissionChecker: R35UIStubPermissions(),
                speechAssets: R35UIStubSpeechAssets(),
                configurationStore: InMemoryProviderConfigurationStore(
                    initialSelection: .appleFoundationModels,
                    initialEndpoints: [localChat]
                ),
                backendBuilder: R35UIStubBuilder(),
                ollamaClassifier: R35UIStubClassifier()
            )
            let uiStore = SessionUIStore(coordinator: coordinator)
            _ = await coordinator.refreshSystemReadiness()
            await uiStore.syncFromCoordinator()

            let staleRow = try XCTUnwrap(ModelPickerDescriptor.resolve(from: uiStore).endpointRows.first(where: { $0.id == epID }))
            let draftState = ModelPickerDraftState()
            let interaction = ModelPickerInteractionController(coordinator: uiStore, draftState: draftState)

            // Move store & coordinator to /relay/v1 -> stale row ack rejected.
            uiStore.upsertEndpointConfiguration(relayChat, apiKey: nil)
            await uiStore.flushPendingCoordinatorCommands()
            interaction.acknowledgeExternalOllamaRoute(staleRow)
            XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == epID })?.externalRouteAcknowledged, false)
            await uiStore.flushPendingCoordinatorCommands()
            let coordAfterRelay = await coordinator.currentEndpointConfigurations().first(where: { $0.id == epID })
            XCTAssertEqual(coordAfterRelay?.externalRouteAcknowledged, false)

            // Move store & coordinator to .responses -> stale row ack rejected.
            uiStore.upsertEndpointConfiguration(localResponses, apiKey: nil)
            await uiStore.flushPendingCoordinatorCommands()
            interaction.acknowledgeExternalOllamaRoute(staleRow)
            XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == epID })?.externalRouteAcknowledged, false)
            await uiStore.flushPendingCoordinatorCommands()
            let coordAfterResponses = await coordinator.currentEndpointConfigurations().first(where: { $0.id == epID })
            XCTAssertEqual(coordAfterResponses?.externalRouteAcknowledged, false)

            // Move back to exact localChat -> stale row matches and ack succeeds.
            uiStore.upsertEndpointConfiguration(localChat, apiKey: nil)
            await uiStore.flushPendingCoordinatorCommands()
            interaction.acknowledgeExternalOllamaRoute(staleRow)
            XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == epID })?.externalRouteAcknowledged, true)
            await uiStore.flushPendingCoordinatorCommands()
            let coordAfterExact = await coordinator.currentEndpointConfigurations().first(where: { $0.id == epID })
            XCTAssertEqual(coordAfterExact?.externalRouteAcknowledged, true)

            // saveEditedEndpoint changing only apiStyle resets ack to false.
            let ackedConfig = try XCTUnwrap(uiStore.endpointConfigurations.first(where: { $0.id == epID }))
            draftState.updateDraft(for: ackedConfig) { $0.apiStyle = .responses }
            XCTAssertTrue(interaction.saveEditedEndpoint(for: ackedConfig))
            XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == epID })?.externalRouteAcknowledged, false)
            await uiStore.flushPendingCoordinatorCommands()
            let coordAfterStyleEdit = await coordinator.currentEndpointConfigurations().first(where: { $0.id == epID })
            XCTAssertEqual(coordAfterStyleEdit?.apiStyle, .responses)
            XCTAssertEqual(coordAfterStyleEdit?.externalRouteAcknowledged, false)
        }
    }

    @MainActor
    func testR36A1NonOllamaRouteEditOptimisticallyResetsExternalRouteAck() async throws {
        struct R36A1Perception: PerceptionCapturing {
            func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
                ObservationSnapshot(
                    epoch: epoch,
                    capturedAtContinuousTicks: 0,
                    frontmostBundleID: "com.example.test",
                    frontmostAppName: "Test",
                    windowTitle: "Window",
                    candidates: []
                )
            }
        }
        actor R36A1Motor: MotorExecuting {
            func execute(action: ActionSpec, candidate: CandidateElement?, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func executeResolved(action: ActionSpec, candidate: CandidateElement?, targetContext: MotorTargetContext, snapshotEpoch: UInt64, stepIndex: Int, speedProfile: ActionSpeedProfile, abortToken: AbortToken) async -> MotorOutcome { .droppedStaleEpochOrDrift }
            func setComposerMotorHold(_ isHeld: Bool) async {}
            func runScriptedOpenLoopPlan(targetsQuartzPt: [CGPoint], candidates: [CandidateElement?], snapshotEpoch: UInt64, speedProfile: ActionSpeedProfile, abortToken: AbortToken, onStepEmitted: @Sendable (MotorDispatchRecord) -> Void) async -> [MotorDispatchRecord] { [] }
            func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
        }
        struct R36A1Backend: ModelBackend {
            let id: BackendID = .appleFoundationModels
            let latencyClass: BackendLatencyClass = .classBLocalOrFM
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(acceptsText: true, acceptsStillImages: true, structuredOutput: .generable, supportsStreaming: true, contextWindowTokens: 4096, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge { .appleFoundationModelsDefault }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func cancelActiveTurn() async {}
        }
        struct R36A1Permissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }
        actor R36A1SpeechAssets: SpeechAssetManaging {
            func supportedLocales() async -> Set<String> { ["ja_JP"] }
            func installedLocales() async -> Set<String> { ["ja_JP"] }
            func requestInstall(locale: String) async throws {}
        }
        actor R36A1Builder: ModelBackendBuilding {
            func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend { R36A1Backend() }
            func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode { .systemDataProtectionKeychain }
            func clearAPIKey(for originURL: URL) async throws {}
            func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
        }

        let makeBaseCustom: () -> EndpointConfiguration = {
            EndpointConfiguration(
                id: UUID(),
                displayName: "Custom Acked",
                preset: .openAICompatibleCustom,
                baseURLString: "https://r36a1.example.test/v1",
                apiStyle: .chatCompletions,
                modelIdentifier: "model-v1",
                externalRouteAcknowledged: true
            )
        }

        // Part A: ModelPickerInteractionController.saveEditedEndpoint directly resets ack on apiStyle, baseURLString, and modelIdentifier edits, preserves on displayName-only edit.
        for kind in ["apiStyle", "baseURL", "model", "displayNameOnly"] {
            let base = makeBaseCustom()
            let recording = RecordingSettingsSessionCoordinator()
            recording.upsertEndpointConfiguration(base, apiKey: nil)

            let draftState = ModelPickerDraftState()
            let interaction = ModelPickerInteractionController(coordinator: recording, draftState: draftState)
            switch kind {
            case "apiStyle":
                draftState.updateDraft(for: base) { $0.apiStyle = .responses }
            case "baseURL":
                draftState.updateDraft(for: base) { $0.baseURLString = "https://r36a1-other.example.test/v1" }
            case "model":
                draftState.updateDraft(for: base) { $0.modelIdentifier = "model-v2-cloud" }
            default:
                draftState.updateDraft(for: base) { $0.displayName = "Custom Renamed" }
            }

            XCTAssertTrue(interaction.saveEditedEndpoint(for: base))
            let expectedAck = (kind == "displayNameOnly")
            XCTAssertEqual(
                recording.upsertedEndpoints.last?.config.externalRouteAcknowledged,
                expectedAck,
                "ModelPicker saveEditedEndpoint ack mismatch for \(kind)"
            )
        }

        // Part B: SessionUIStore.upsertEndpointConfiguration optimistically resets ack BEFORE flush on non-Ollama apiStyle, baseURLString, and modelIdentifier edits, preserves on displayName-only edit.
        for kind in ["apiStyle", "baseURL", "model", "displayNameOnly"] {
            let base = makeBaseCustom()
            let coordinator = SessionCoordinator(
                perception: R36A1Perception(),
                backend: R36A1Backend(),
                motorExecutor: R36A1Motor(),
                permissionChecker: R36A1Permissions(),
                speechAssets: R36A1SpeechAssets(),
                configurationStore: InMemoryProviderConfigurationStore(initialSelection: .appleFoundationModels, initialEndpoints: [base]),
                backendBuilder: R36A1Builder()
            )
            let uiStore = SessionUIStore(coordinator: coordinator)
            await uiStore.flushPendingCoordinatorCommands()
            await uiStore.syncFromCoordinator()

            var edited = base
            switch kind {
            case "apiStyle":
                edited.apiStyle = .responses
            case "baseURL":
                edited.baseURLString = "https://r36a1-other.example.test/v1"
            case "model":
                edited.modelIdentifier = "model-v2-cloud"
            default:
                edited.displayName = "Custom Renamed"
            }

            uiStore.upsertEndpointConfiguration(edited, apiKey: nil)
            let expectedAck = (kind == "displayNameOnly")
            XCTAssertEqual(
                uiStore.endpointConfigurations.first(where: { $0.id == base.id })?.externalRouteAcknowledged,
                expectedAck,
                "SessionUIStore optimistic ack mismatch for \(kind)"
            )
            await uiStore.flushPendingCoordinatorCommands()
            let coordEP = await coordinator.currentEndpointConfigurations().first(where: { $0.id == base.id })
            XCTAssertEqual(coordEP?.externalRouteAcknowledged, expectedAck, "Coordinator ack mismatch for \(kind)")
        }
    }

    @MainActor
    func testR37A1MovingEndpointOntoSharedOriginPreservesDestinationOriginAPIKey() async throws {
        struct R37A1Permissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }
        struct R37A1Backend: ModelBackend {
            let id: BackendID = .appleFoundationModels
            let latencyClass: BackendLatencyClass = .classBLocalOrFM
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(acceptsText: true, acceptsStillImages: true, structuredOutput: .generable, supportsStreaming: true, contextWindowTokens: 4096, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge { .appleFoundationModelsDefault }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                AsyncThrowingStream { $0.finish() }
            }
            func cancelActiveTurn() async {}
        }
        actor R37A1SpeechAssets: SpeechAssetManaging {
            func supportedLocales() async -> Set<String> { ["ja_JP"] }
            func installedLocales() async -> Set<String> { ["ja_JP"] }
            func requestInstall(locale: String) async throws {}
        }
        actor R37A1SpyBuilder: ModelBackendBuilding {
            private var keys: [String: String] = [:]
            private(set) var clearCalls: [String] = []
            private static func originKey(_ url: URL) -> String {
                CanonicalOrigin(urlString: url.absoluteString)?.originString ?? url.absoluteString
            }
            func seedKey(_ key: String, for origin: String) { keys[origin] = key }
            func key(for origin: String) -> String? { keys[origin] }
            func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend {
                R37A1Backend()
            }
            func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
                let k = Self.originKey(originURL)
                if let apiKey { keys[k] = apiKey } else { keys.removeValue(forKey: k) }
                return .systemDataProtectionKeychain
            }
            func clearAPIKey(for originURL: URL) async throws {
                let k = Self.originKey(originURL)
                clearCalls.append(k)
                keys.removeValue(forKey: k)
            }
            func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
        }

        let origin0 = "https://r37a1-o0.example.test"
        let origin1 = "https://r37a1-o1.example.test"
        let origin2 = "https://r37a1-o2.example.test"
        let canon0 = "\(origin0):443"
        let canon1 = "\(origin1):443"

        // Part A: ModelPickerInteractionController passes apiKey == nil when moving onto shared origin, "" when moving onto unshared origin.
        do {
            let epA = EndpointConfiguration(id: UUID(), displayName: "A", preset: .openAICompatibleCustom, baseURLString: "\(origin0)/v1", modelIdentifier: "m-a")
            let epB = EndpointConfiguration(id: UUID(), displayName: "B", preset: .openAICompatibleCustom, baseURLString: "\(origin1)/v1", modelIdentifier: "m-b")
            let recording = RecordingSettingsSessionCoordinator()
            recording.upsertEndpointConfiguration(epA, apiKey: "k-o0")
            recording.upsertEndpointConfiguration(epB, apiKey: "k-o1")

            let draftState = ModelPickerDraftState()
            let interaction = ModelPickerInteractionController(coordinator: recording, draftState: draftState)

            draftState.updateDraft(for: epA) { $0.baseURLString = "\(origin1)/v1" }
            XCTAssertTrue(interaction.saveEditedEndpoint(for: epA))
            XCTAssertNil(recording.upsertedEndpoints.last?.apiKey)

            let updatedA = try XCTUnwrap(recording.endpointConfigurations.first(where: { $0.id == epA.id }))
            draftState.updateDraft(for: updatedA) { $0.baseURLString = "\(origin2)/v1" }
            XCTAssertTrue(interaction.saveEditedEndpoint(for: updatedA))
            XCTAssertEqual(recording.upsertedEndpoints.last?.apiKey, "")
        }

        // Part B: ModelSwitchController preserves shared destination origin key even if caller passes apiKey: "", clears unshared source key, and still permits same-origin explicit clear.
        do {
            let epA = EndpointConfiguration(id: UUID(), displayName: "A", preset: .openAICompatibleCustom, baseURLString: "\(origin0)/v1", modelIdentifier: "m-a")
            let epB = EndpointConfiguration(id: UUID(), displayName: "B", preset: .openAICompatibleCustom, baseURLString: "\(origin1)/v1", modelIdentifier: "m-b")
            var movedA = epA
            movedA.baseURLString = "\(origin1)/v1"

            let store = InMemoryProviderConfigurationStore(initialSelection: .appleFoundationModels, initialEndpoints: [epA, epB])
            let builder = R37A1SpyBuilder()
            await builder.seedKey("k-o0", for: canon0)
            await builder.seedKey("k-o1", for: canon1)
            let controller = ModelSwitchController(configurationStore: store, backendBuilder: builder)
            let readiness = SystemReadinessController(
                permissionMonitor: PermissionMonitor(checker: R37A1Permissions()),
                speechAssets: R37A1SpeechAssets(),
                availabilityProvider: nil,
                ollamaClassifier: FailClosedOllamaTagClassifier()
            )
            _ = await controller.restoreInitialSelection(readinessController: readiness)

            let moveOut = await controller.upsertEndpointConfiguration(movedA, apiKey: "", readinessController: readiness)
            let keyO0AfterMove = await builder.key(for: canon0)
            let keyO1AfterMove = await builder.key(for: canon1)
            let clearsAfterMove = await builder.clearCalls
            XCTAssertTrue(moveOut.didClearPreviousOriginKey)
            XCTAssertNil(keyO0AfterMove)
            XCTAssertEqual(keyO1AfterMove, "k-o1")
            XCTAssertEqual(clearsAfterMove, [canon0])

            _ = await controller.upsertEndpointConfiguration(epB, apiKey: "", readinessController: readiness)
            let keyO1AfterClear = await builder.key(for: canon1)
            let clearsAfterClear = await builder.clearCalls
            XCTAssertNil(keyO1AfterClear)
            XCTAssertEqual(clearsAfterClear, [canon0, canon1])
        }
    }

    private struct UITaskWaitState<T: Sendable>: Sendable {
        var finished = false
        var continuation: CheckedContinuation<T?, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private static func awaitUITaskCompletion<T: Sendable>(
        _ task: Task<T, Never>,
        timeout: Duration = .seconds(2)
    ) async -> T? {
        let stateLock = OSAllocatedUnfairLock(initialState: UITaskWaitState<T>())
        let resumeOnce: @Sendable (T?) -> Void = { value in
            let (continuation, timeoutTask) = stateLock.withLock {
                state -> (CheckedContinuation<T?, Never>?, Task<Void, Never>?) in
                guard !state.finished else { return (nil, nil) }
                state.finished = true
                let cont = state.continuation
                let timer = state.timeoutTask
                state.continuation = nil
                state.timeoutTask = nil
                return (cont, timer)
            }
            timeoutTask?.cancel()
            continuation?.resume(returning: value)
        }
        return await withCheckedContinuation { continuation in
            stateLock.withLock { state in
                state.continuation = continuation
            }
            let waiterTask = Task.detached {
                let result = await task.value
                resumeOnce(result)
            }
            let timeoutTask = Task.detached {
                try? await Task.sleep(for: timeout)
                waiterTask.cancel()
                resumeOnce(nil)
            }
            let cancelImmediately = stateLock.withLock { state -> Bool in
                if state.finished {
                    return true
                }
                state.timeoutTask = timeoutTask
                return false
            }
            if cancelImmediately {
                timeoutTask.cancel()
            }
        }
    }

    @MainActor
    private func collectAXIdentifiers(in root: Any) -> Set<String> {
        var identifiers: Set<String> = []
        var visited: Set<ObjectIdentifier> = []
        visitAXIdentifiers(root, visited: &visited, into: &identifiers)
        return identifiers
    }

    @MainActor
    private func visitAXIdentifiers(
        _ raw: Any,
        visited: inout Set<ObjectIdentifier>,
        into identifiers: inout Set<String>
    ) {
        let objectID = ObjectIdentifier(raw as AnyObject)
        guard visited.insert(objectID).inserted else {
            return
        }
        if let element = raw as? (any NSAccessibilityProtocol) {
            if let identifier = element.accessibilityIdentifier(), !identifier.isEmpty {
                identifiers.insert(identifier)
            }
            if let children = element.accessibilityChildren() {
                for child in children {
                    visitAXIdentifiers(child, visited: &visited, into: &identifiers)
                }
            }
            if let contents = element.accessibilityContents() {
                for item in contents {
                    visitAXIdentifiers(item, visited: &visited, into: &identifiers)
                }
            }
        }
        if let nsView = raw as? NSView {
            for subview in nsView.subviews {
                visitAXIdentifiers(subview, visited: &visited, into: &identifiers)
            }
        }
    }

    @MainActor
    private func containsBlurEffectView(in view: NSView) -> Bool {
        let typeName = String(describing: type(of: view))
        if typeName.contains("VisualEffect") {
            return true
        }
        return view.subviews.contains { containsBlurEffectView(in: $0) }
    }
}
