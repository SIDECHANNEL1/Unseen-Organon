import AppKit
import CoreGraphics
import Foundation
import Observation
import SkydiveCore
import SkydiveOrchestrator
import SkydiveUI
import SwiftUI
import XCTest
import os

// MARK: - Deterministic UI & Orchestrator Seams

@MainActor
@Observable
private final class RecordingOnboardingCoordinator: SessionCoordinating {
    var sessionState: SessionState = .idle
    var inputModality: InputModality = .text
    var actionSpeedProfile: ActionSpeedProfile = .balanced
    var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    var transcriptEntries: [TranscriptEntry] = []
    var turnInspectorEntries: [TurnInspectorEntry] = []
    var isTurnInspectorPresented: Bool = false
    var hasActiveOverlays: Bool = false

    var hasCompletedInitialOnboarding: Bool = false
    var permissionStatuses: [PermissionKind: Bool] = [
        .screenRecording: false,
        .accessibility: false,
        .inputMonitoring: false,
        .microphone: false
    ]
    var supportedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var installedSpeechLocales: Set<String> = []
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
    var requestedSpeechPackLocales: [String] = []
    var startWithTextOnlyCount: Int = 0
    var handledInlineControls: [InlineControlID] = []
    var toggleModalityCount: Int = 0

    // M3 voice readiness & byte-progress overrides (defaults preserve all M1b tests unchanged)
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
        toggleModalityCount += 1
        inputModality = inputModality.toggled
    }

    func setMicMuted(_ muted: Bool) {}
    func setActionSpeedProfile(_ profile: ActionSpeedProfile) { actionSpeedProfile = profile }
    func stopSession() { sessionState = .stopped }
    func resumeSession() { sessionState = .idle }
    func resumeTaskOnlyMuted() { sessionState = .idle }
    func clearAnnotations() { hasActiveOverlays = false }

    func handleInlineControl(_ control: InlineControlID) {
        handledInlineControls.append(control)
    }

    func refreshSystemReadiness() {
        refreshReadinessCount += 1
    }

    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {
        openedSettingsTargets.append(target)
    }

    func requestSpeechPackInstall(locale: String) {
        requestedSpeechPackLocales.append(locale)
        sessionState = .paused(.speechAssetMissing(localeIdentifier: locale))
    }

    func startWithTextOnly() {
        startWithTextOnlyCount += 1
        hasCompletedInitialOnboarding = true
        inputModality = .text
        sessionState = .idle
    }

    func selectModel(_ selection: SavedModelSelection) { savedModelSelection = selection }
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {}
    func acknowledgeExternalRoute(for endpointID: UUID) {}
    func testConnectionAndCapabilities(for endpointID: UUID) {}
    func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) { summonShortcut = shortcut }
    func setInitialInputModalityPreference(_ modality: InputModality) { initialInputModalityPreference = modality }
    func setSelectedSpeechLocale(_ locale: String) { selectedSpeechLocale = locale }
    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {
        ttsVoiceIdentifier = voiceID
        ttsRate = rate
        isTTSMuted = muted
    }
    func setAppearanceMode(_ mode: AppearanceMode) { appearanceMode = mode }
    func setHUDSnapCorner(_ corner: HUDSnapCorner) { hudSnapCorner = corner }
    func clearTurnInspector() { turnInspectorEntries.removeAll() }
    func setEvalJSONLLoggingEnabled(_ enabled: Bool) { isEvalJSONLLoggingEnabled = enabled }
}

private struct FakePermissionState: Sendable {
    var grants: [PermissionKind: Bool]
    var hasMicHardware: Bool
    var openedTargets: [SettingsNavigationTarget]
}

private final class FakeOnboardingPermissionChecker: PermissionChecking, Sendable {
    private let lock: OSAllocatedUnfairLock<FakePermissionState>

    init(
        grants: [PermissionKind: Bool],
        hasMicHardware: Bool
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: FakePermissionState(
                grants: grants,
                hasMicHardware: hasMicHardware,
                openedTargets: []
            )
        )
    }

    func setGranted(_ granted: Bool, for kind: PermissionKind) {
        lock.withLock { $0.grants[kind] = granted }
    }

    func openedTargets() -> [SettingsNavigationTarget] {
        lock.withLock { $0.openedTargets }
    }

    func isGranted(_ kind: PermissionKind) -> Bool {
        lock.withLock { $0.grants[kind] ?? false }
    }

    func hasAudioInputDevice() -> Bool {
        lock.withLock { $0.hasMicHardware }
    }

    func openSystemSettings(for target: SettingsNavigationTarget) {
        lock.withLock { $0.openedTargets.append(target) }
    }
}

private struct FakeSpeechAssetError: Error, Sendable {}

private actor FakeOnboardingSpeechAssets: SpeechAssetManaging {
    private var supported: Set<String>
    private var installed: Set<String>

    init(
        supported: Set<String> = ["ja_JP", "en_US"],
        installed: Set<String> = []
    ) {
        self.supported = supported
        self.installed = installed
    }

    func supportedLocales() async -> Set<String> {
        supported
    }

    func installedLocales() async -> Set<String> {
        installed
    }

    func requestInstall(locale: String) async throws {
        throw FakeSpeechAssetError()
    }
}

private struct StubPerceptionCapturer: PerceptionCapturing, Sendable {
    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        ObservationSnapshot(epoch: epoch, capturedAtContinuousTicks: 1)
    }
}

private struct StubModelNotReadyBackend: ModelBackend, Sendable {
    let id: BackendID = .appleFoundationModels
    let latencyClass: BackendLatencyClass = .classBLocalOrFM

    func probeReadiness() async -> BackendReadiness {
        .unavailable(.modelNotReady)
    }

    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .generable,
            tokenCounter: .exactRuntime,
            allowsConcurrentTurns: false
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        .appleFoundationModelsDefault
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        42
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: ProviderError.modelUnavailable(.modelNotReady))
        }
    }

    func cancelActiveTurn() async {}
}

private actor StubMotorExecutor: MotorExecuting {
    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        .failed("Unused in onboarding readiness unit tests")
    }

    func setComposerMotorHold(_ isHeld: Bool) async {}

    func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?],
        snapshotEpoch: UInt64,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken,
        onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
    ) async -> [MotorDispatchRecord] {
        []
    }

    func drainDispatchLog() async -> [MotorDispatchRecord] {
        []
    }
}

// MARK: - Accessibility Tree Snapshot Helper

@MainActor
private struct AXNodeSnapshot {
    let identifier: String
    let role: NSAccessibility.Role?
    let label: String?
    let title: String?
    let valueString: String?
    let element: any NSAccessibilityProtocol

    var effectiveText: String? {
        if let label, !label.isEmpty {
            return label
        }
        if let title, !title.isEmpty {
            return title
        }
        if let valueString, !valueString.isEmpty {
            return valueString
        }
        return nil
    }
}

// MARK: - Test Suite

final class OnboardingReadinessTests: XCTestCase {
    @MainActor
    func testLaunchTimeTCCDenialBadgesMacOS273ProtectionNoteAndOptionalInputMonitoringDisclosure() throws {
        // 1. All permissions ungranted at launch, 0 microphone devices, uninstalled ja_JP speech pack.
        let initial = SystemReadinessChecklistDescriptor.resolve(
            permissionStatuses: [
                .screenRecording: false,
                .accessibility: false,
                .inputMonitoring: false,
                .microphone: false
            ],
            hasAudioInputDevice: false,
            supportedSpeechLocales: ["ja_JP", "en_US"],
            installedSpeechLocales: ["en_US"],
            selectedSpeechLocale: "ja-JP",
            sessionState: .idle,
            inputModality: .text
        )

        XCTAssertEqual(initial.headerTitle, "Set Up Skydive")
        XCTAssertEqual(
            initial.headerSubtitle,
            "Allow screen and app access so Skydive can see and help on your Mac."
        )
        XCTAssertEqual(initial.recheckReadinessLabel, "Re-check Readiness")
        XCTAssertEqual(initial.headerReadinessBadgeLabel, "2 permissions needed")
        XCTAssertEqual(initial.headerReadinessTone, .amber)
        XCTAssertFalse(initial.areCoreRequiredPermissionsGranted)
        XCTAssertEqual(initial.deniedLaunchRequiredPermissions, [.screenRecording, .accessibility])
        XCTAssertNil(initial.inlineBanner)
        XCTAssertEqual(initial.startWithTextOnlyLabel, "Start with Text Only")
        XCTAssertEqual(
            initial.footerDefaultModelNote,
            "Starts with Apple Foundation Models on this Mac and never switches to the cloud automatically."
        )
        XCTAssertTrue(initial.isStartWithTextOnlyEnabled)
        XCTAssertFalse(initial.hasAudioInputDevice)
        XCTAssertEqual(initial.selectedSpeechLocale, "ja_JP")
        XCTAssertFalse(initial.isSelectedSpeechLocaleInstalled)

        // Exact 4-item checklist hierarchy from DESIGN.md §6.3
        XCTAssertEqual(
            initial.items.map(\.id),
            [
                .screenRecording,
                .accessibilityAndAppControl,
                .inputMonitoring,
                .voiceAndSpeechPacks
            ]
        )
        XCTAssertEqual(initial.items.map(\.stepNumber), [1, 2, 3, 4])

        // Item 1: Screen Recording launch-time TCC denial badge + Finder drag-app-icon guidance
        let screenItem = try XCTUnwrap(initial.item(.screenRecording))
        XCTAssertEqual(screenItem.title, "Screen Recording")
        XCTAssertFalse(screenItem.isOptional)
        XCTAssertEqual(screenItem.requirementLabel, "Required")
        XCTAssertFalse(screenItem.isPermissionGranted)
        XCTAssertTrue(screenItem.badge.isLaunchTCCDenial)
        XCTAssertEqual(screenItem.badge.kind, .launchTCCDenied)
        XCTAssertEqual(screenItem.badge.label, "Needs permission")
        XCTAssertEqual(screenItem.badge.tone, .amber)
        XCTAssertEqual(screenItem.summaryText, "Lets Skydive see the active window when you ask for help.")
        XCTAssertTrue(screenItem.detailNote.contains("Finder"))
        XCTAssertTrue(screenItem.detailNote.contains("Turn the switch off and back on"))
        XCTAssertTrue(screenItem.detailNote.contains("signature"))
        XCTAssertTrue(screenItem.showsOpenSettingsButton(isExpanded: false))
        XCTAssertTrue(screenItem.showsOpenSettingsButton(isExpanded: true))
        XCTAssertEqual(screenItem.openSettingsLabel, "Open Privacy Settings")
        XCTAssertEqual(screenItem.settingsTarget, .permission(.screenRecording))

        // Item 2: Accessibility & App Control launch-time TCC denial badge + macOS 27.3 protection note
        let axItem = try XCTUnwrap(initial.item(.accessibilityAndAppControl))
        XCTAssertEqual(axItem.title, "Accessibility & App Control")
        XCTAssertFalse(axItem.isOptional)
        XCTAssertEqual(axItem.requirementLabel, "Required")
        XCTAssertFalse(axItem.isPermissionGranted)
        XCTAssertTrue(axItem.badge.isLaunchTCCDenial)
        XCTAssertEqual(axItem.badge.kind, .launchTCCDenied)
        XCTAssertEqual(axItem.badge.label, "Needs permission")
        XCTAssertEqual(axItem.badge.tone, .amber)
        XCTAssertEqual(axItem.summaryText, "Lets Skydive read controls and click or type on your behalf.")
        XCTAssertTrue(axItem.detailNote.contains("macOS 27.3"))
        XCTAssertTrue(axItem.detailNote.contains("System & App Protection Override"))
        XCTAssertTrue(axItem.detailNote.contains("Turn the switch off and back on"))
        XCTAssertTrue(axItem.detailNote.contains("signature"))
        XCTAssertTrue(axItem.showsOpenSettingsButton(isExpanded: false))
        XCTAssertTrue(axItem.showsOpenSettingsButton(isExpanded: true))
        XCTAssertEqual(axItem.openSettingsLabel, "Open Privacy Settings")
        XCTAssertEqual(axItem.settingsTarget, .permission(.accessibility))

        // Item 3: Optional Input Monitoring with explicit Escx2 & fallback disclosure (NOT a blocking denial badge)
        let inputItem = try XCTUnwrap(initial.item(.inputMonitoring))
        XCTAssertEqual(inputItem.title, "Input Monitoring")
        XCTAssertTrue(inputItem.isOptional)
        XCTAssertEqual(inputItem.requirementLabel, "Optional")
        XCTAssertFalse(inputItem.isPermissionGranted)
        XCTAssertFalse(inputItem.badge.isLaunchTCCDenial)
        XCTAssertEqual(inputItem.badge.kind, .optionalNotGranted)
        XCTAssertEqual(inputItem.badge.label, "Not granted")
        XCTAssertEqual(inputItem.badge.tone, .neutral)
        XCTAssertEqual(
            inputItem.summaryText,
            "Optional shortcut support for stopping tasks from the keyboard in any app."
        )
        XCTAssertTrue(inputItem.showsOpenSettingsButton(isExpanded: false))
        XCTAssertTrue(inputItem.showsOpenSettingsButton(isExpanded: true))
        XCTAssertTrue(inputItem.detailNote.contains("Turn the switch off and back on"))
        XCTAssertTrue(inputItem.detailNote.contains("signature"))
        XCTAssertTrue(inputItem.combinedGuidanceText.contains("Esc×2"))
        XCTAssertTrue(inputItem.combinedGuidanceText.contains("Input Monitoring"))
        XCTAssertTrue(inputItem.combinedGuidanceText.contains("mouse takeover"))
        XCTAssertTrue(inputItem.combinedGuidanceText.contains("HUD Stop"))
        XCTAssertEqual(inputItem.openSettingsLabel, "Open Privacy Settings")
        XCTAssertEqual(inputItem.settingsTarget, .permission(.inputMonitoring))

        // Item 4: Optional Voice & On-Device Speech Packs with 0 mic devices + uninstalled ja_JP
        let voiceItem = try XCTUnwrap(initial.item(.voiceAndSpeechPacks))
        XCTAssertEqual(voiceItem.title, "Voice & On-Device Speech Packs")
        XCTAssertTrue(voiceItem.isOptional)
        XCTAssertEqual(voiceItem.requirementLabel, "Optional")
        XCTAssertFalse(voiceItem.badge.isLaunchTCCDenial)
        XCTAssertEqual(voiceItem.badge.kind, .optionalNoMicrophone)
        XCTAssertEqual(voiceItem.badge.label, "No microphone")
        XCTAssertEqual(voiceItem.summaryText, "Optional spoken commands recognized on this Mac.")
        XCTAssertTrue(voiceItem.showsSpeechPackControls(isExpanded: false))
        XCTAssertTrue(voiceItem.showsSpeechPackControls(isExpanded: true))
        XCTAssertTrue(voiceItem.showsOpenSettingsButton(isExpanded: false))
        XCTAssertTrue(voiceItem.showsOpenSettingsButton(isExpanded: true))
        XCTAssertTrue(voiceItem.detailNote.contains("Start with Text Only"))
        XCTAssertFalse(voiceItem.detailNote.contains("Turn the switch off and back on"))
        XCTAssertEqual(voiceItem.installSpeechPackLabel, "Install Speech Pack")
        XCTAssertEqual(
            voiceItem.speechLocaleStatuses.map(\.chipLabel),
            ["Japanese · Not installed", "English · Installed"]
        )

        // Mic hardware present without microphone permission -> "Needs microphone" + collapsed Open Privacy Settings
        let micNeeded = SystemReadinessChecklistDescriptor.resolve(
            permissionStatuses: [
                .screenRecording: true,
                .accessibility: true,
                .inputMonitoring: false,
                .microphone: false
            ],
            hasAudioInputDevice: true,
            supportedSpeechLocales: ["ja_JP", "en_US"],
            installedSpeechLocales: [],
            selectedSpeechLocale: "ja_JP"
        )
        XCTAssertEqual(micNeeded.item(.voiceAndSpeechPacks)?.badge.label, "Needs microphone")
        XCTAssertEqual(micNeeded.item(.voiceAndSpeechPacks)?.showsOpenSettingsButton(isExpanded: false), true)

        // 2. Grant Screen Recording only -> 1 permission needed (Accessibility remains ungranted)
        let partialGrant = SystemReadinessChecklistDescriptor.resolve(
            permissionStatuses: [
                .screenRecording: true,
                .accessibility: false,
                .inputMonitoring: false,
                .microphone: true
            ],
            hasAudioInputDevice: true,
            supportedSpeechLocales: ["ja_JP", "en_US"],
            installedSpeechLocales: [],
            selectedSpeechLocale: "ja_JP"
        )
        XCTAssertEqual(partialGrant.headerReadinessBadgeLabel, "1 permission needed")
        XCTAssertEqual(partialGrant.deniedLaunchRequiredPermissions, [.accessibility])
        XCTAssertEqual(partialGrant.item(.screenRecording)?.badge.label, "Ready")
        XCTAssertEqual(partialGrant.item(.screenRecording)?.badge.isLaunchTCCDenial, false)
        XCTAssertEqual(partialGrant.item(.screenRecording)?.showsOpenSettingsButton(isExpanded: false), false)
        XCTAssertEqual(partialGrant.item(.screenRecording)?.showsOpenSettingsButton(isExpanded: true), false)
        XCTAssertEqual(
            partialGrant.item(.accessibilityAndAppControl)?.badge.label,
            "Needs permission"
        )
        XCTAssertEqual(
            partialGrant.item(.voiceAndSpeechPacks)?.badge.label,
            "Speech pack needed"
        )

        // 3. Grant all permissions & install ja_JP -> All set, install button hidden
        let allReady = SystemReadinessChecklistDescriptor.resolve(
            permissionStatuses: [
                .screenRecording: true,
                .accessibility: true,
                .inputMonitoring: true,
                .microphone: true
            ],
            hasAudioInputDevice: true,
            supportedSpeechLocales: ["ja_JP", "en_US"],
            installedSpeechLocales: ["ja_JP", "en_US"],
            selectedSpeechLocale: "ja_JP"
        )
        XCTAssertTrue(allReady.areCoreRequiredPermissionsGranted)
        XCTAssertTrue(allReady.deniedLaunchRequiredPermissions.isEmpty)
        XCTAssertEqual(allReady.headerReadinessBadgeLabel, "All set")
        XCTAssertEqual(allReady.headerReadinessTone, .activeCyan)
        XCTAssertEqual(allReady.item(.screenRecording)?.badge.label, "Ready")
        XCTAssertEqual(allReady.item(.accessibilityAndAppControl)?.badge.label, "Ready")
        XCTAssertEqual(allReady.item(.inputMonitoring)?.badge.label, "Ready")
        XCTAssertEqual(allReady.item(.voiceAndSpeechPacks)?.badge.label, "Ready")
        XCTAssertNil(allReady.item(.voiceAndSpeechPacks)?.installSpeechPackLabel)
    }

    @MainActor
    func testStartWithTextOnlyTransitionsRealSessionCoordinatorAndUIStoreToIdleTextModeWithZeroMicDevices() async throws {
        _ = NSApplication.shared

        let fakePermissions = FakeOnboardingPermissionChecker(
            grants: [
                .screenRecording: false,
                .accessibility: false,
                .inputMonitoring: false,
                .microphone: false
            ],
            hasMicHardware: false
        )
        let fakeSpeech = FakeOnboardingSpeechAssets(
            supported: ["ja_JP", "en_US"],
            installed: []
        )

        let coordinator = SessionCoordinator(
            perception: StubPerceptionCapturer(),
            backend: StubModelNotReadyBackend(),
            motorExecutor: StubMotorExecutor(),
            permissionChecker: fakePermissions,
            speechAssets: fakeSpeech,
            selectedSpeechLocale: "ja_JP"
        )
        let uiStore = SessionUIStore(coordinator: coordinator)

        await coordinator.refreshSystemReadiness()
        // Trigger M1 honest fail-closed speech pack install before starting Text-Only mode.
        await coordinator.requestSpeechPackInstall(locale: "ja_JP")
        await uiStore.syncFromCoordinator()

        XCTAssertFalse(uiStore.hasCompletedInitialOnboarding)
        XCTAssertFalse(uiStore.hasAudioInputDevice, "Test fixture must represent 0 audio input devices")
        XCTAssertEqual(uiStore.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Speech Pack Needed")
        XCTAssertEqual(uiStore.statePresentation.inlineBannerTitle, "On-Device Speech Pack Required (ja_JP)")

        let ownSurfaceBox = OwnSurfaceBox(initialSnapshot: .empty)
        var didStartCallbackCount = 0
        let controller = OnboardingWindowController(
            coordinator: uiStore,
            contentRect: NSRect(x: 120, y: 160, width: 660, height: 680),
            ownSurfaceBox: ownSurfaceBox,
            onDidStartWithTextOnly: {
                didStartCallbackCount += 1
            }
        )
        defer { controller.close() }

        controller.showOnboarding(
            visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 900),
            makeKey: false
        )
        XCTAssertTrue(controller.isWindowVisible)
        XCTAssertNotNil(ownSurfaceBox.read().onboardingRectQuartzPt)

        let rootContent = try XCTUnwrap(controller.onboardingWindow.contentView)
        flushHostingViewLayout(rootContent)
        let axNodes = collectAXNodes(in: rootContent)
        let startButtonNode = try XCTUnwrap(
            axNodes[OnboardingAccessibilityID.startWithTextOnlyButton],
            "Expected live AX button for Start with Text Only"
        )
        XCTAssertEqual(startButtonNode.effectiveText, "Start with Text Only")

        // Invoke Start with Text Only through the live Accessibility button press action.
        XCTAssertTrue(startButtonNode.element.accessibilityPerformPress())
        await uiStore.flushCommands()

        XCTAssertEqual(didStartCallbackCount, 1)
        XCTAssertTrue(uiStore.hasCompletedInitialOnboarding)
        XCTAssertEqual(uiStore.inputModality, .text)
        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Idle")
        XCTAssertFalse(uiStore.hasAudioInputDevice)

        let actorState = await coordinator.currentState()
        let actorModality = await coordinator.currentInputModality()
        XCTAssertEqual(actorState, .idle)
        XCTAssertEqual(actorModality, .text)

        // Dismissed onboarding window clears its Quartz rect from OwnSurfaceSnapshot.
        XCTAssertFalse(controller.isWindowVisible)
        XCTAssertNil(controller.visibleFrameQuartzPt)
        XCTAssertNil(ownSurfaceBox.read().onboardingRectQuartzPt)

        // T8-Core (iii): Attempting a turn while Accessibility remains denied pauses cleanly into Paused: Permission Needed.
        uiStore.submitUserText("Step 1 をクリック")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.permissionRevoked(.accessibility)))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Permission Needed")
        XCTAssertEqual(uiStore.statePresentation.inlineBannerTitle, "Accessibility Access Required")
        XCTAssertEqual(
            uiStore.statePresentation.controlLabels,
            ["Open Privacy Settings", "Resume"]
        )

        let revokedChecklist = SystemReadinessChecklistDescriptor.resolve(from: uiStore)
        XCTAssertEqual(revokedChecklist.inlineBanner?.title, "Accessibility Access Required")
        XCTAssertEqual(
            revokedChecklist.inlineBanner?.controlLabels,
            ["Open Privacy Settings", "Resume"]
        )
    }

    @MainActor
    func testOnboardingWindowControllerIsNonModalOpaqueZeroBlurAndPublishesQuartzRectViaMainDisplayHeight() {
        _ = NSApplication.shared

        let siblingWindow = NSWindow(
            contentRect: NSRect(x: 80, y: 120, width: 420, height: 280),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        siblingWindow.isReleasedWhenClosed = false
        defer { siblingWindow.close() }
        siblingWindow.makeKeyAndOrderFront(nil)
        let siblingWasKey = siblingWindow.isKeyWindow

        let realMainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        XCTAssertEqual(OnboardingWindowController.primaryDisplayHeightPt(), realMainDisplayHeight)
        XCTAssertEqual(OnboardingWindow.primaryDisplayHeightPt(), realMainDisplayHeight)

        let existingHUDQuartz = CGRect(x: 330, y: 16, width: 780, height: 156)
        let existingSettingsQuartz = CGRect(x: 100, y: 200, width: 640, height: 480)
        let ownSurfaceBox = OwnSurfaceBox(
            initialSnapshot: OwnSurfaceSnapshot(
                hudRectQuartzPt: existingHUDQuartz,
                settingsRectQuartzPt: existingSettingsQuartz,
                onboardingRectQuartzPt: nil,
                overlayDismissRectsQuartzPt: [CGRect(x: 900, y: 400, width: 24, height: 24)],
                isComposerFocused: true
            )
        )

        let syntheticPrimaryHeightPt: CGFloat = 1080
        let coordinator = RecordingOnboardingCoordinator()
        let controller = OnboardingWindowController(
            coordinator: coordinator,
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 500),
            ownSurfaceBox: ownSurfaceBox,
            primaryDisplayHeightProvider: { syntheticPrimaryHeightPt }
        )
        defer { controller.close() }

        var publishedRects: [CGRect?] = []
        var publishedSnapshots: [OwnSurfaceSnapshot] = []
        controller.onQuartzFrameChanged = { publishedRects.append($0) }
        controller.onOwnSurfaceChanged = { publishedSnapshots.append($0) }

        // Before showing: non-modal, opaque, zero blur, hidden rect is nil.
        let window = controller.onboardingWindow
        XCTAssertNil(NSApp.modalWindow, "Onboarding must never run an AppKit modal session")
        XCTAssertEqual(window.level, .normal)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertTrue(window.styleMask.contains(.miniaturizable))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertFalse(window.hidesOnDeactivate)
        XCTAssertTrue(window.isOpaque)
        XCTAssertEqual(window.backgroundColor.alphaComponent, 1.0, accuracy: 0.0001)
        XCTAssertEqual(window.identifier?.rawValue, OnboardingAccessibilityID.window)
        XCTAssertFalse(controller.isWindowVisible)
        XCTAssertNil(controller.visibleFrameQuartzPt)
        XCTAssertNil(ownSurfaceBox.read().onboardingRectQuartzPt)

        // Show centered inside primary visible frame without stealing key focus when makeKey == false.
        let hostVisibleScreen = OnboardingWindow.primaryVisibleScreenFrameAppKit()
        controller.showOnboarding(visibleScreenFrameAppKit: hostVisibleScreen, makeKey: false)
        XCTAssertTrue(controller.isWindowVisible)
        XCTAssertNil(NSApp.modalWindow)
        if siblingWasKey {
            XCTAssertTrue(siblingWindow.isKeyWindow)
        }
        if let rootView = window.contentView {
            XCTAssertFalse(
                containsBlurEffectView(in: rootView),
                "Onboarding view hierarchy must contain zero translucent NSVisualEffectView instances"
            )
        }

        // Verify deterministic static centering math + live window AppKit -> global top-left Quartz conversion.
        XCTAssertEqual(
            OnboardingWindowController.centeredAppKitFrame(
                windowSize: CGSize(width: 660, height: 680),
                visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1920, height: 1080)
            ),
            CGRect(x: 630, y: 200, width: 660, height: 680)
        )
        XCTAssertEqual(
            OnboardingWindowController.centeredQuartzFrame(
                windowSize: CGSize(width: 660, height: 680),
                visibleScreenFrameAppKit: CGRect(x: 0, y: 40, width: 1920, height: 1040),
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            ),
            CGRect(x: 630, y: 180, width: 660, height: 680)
        )

        // Position within universally unclipped screen coordinates (120..680 x 140..640) where AppKit Y != Quartz Y.
        let movedAppKitFrame = CGRect(x: 120, y: 140, width: 560, height: 500)
        window.setFrame(movedAppKitFrame, display: false)
        let actualWindowFrame = window.frame
        if hostVisibleScreen.contains(movedAppKitFrame) {
            XCTAssertEqual(actualWindowFrame, movedAppKitFrame)
        }
        // For (120, 140, 560, 500) with primaryHeight = 1080: Quartz Y = 1080 - (140 + 500) = 440 (distinct from AppKit y = 140).
        let expectedQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: actualWindowFrame,
            primaryScreenHeightPt: syntheticPrimaryHeightPt
        )
        XCTAssertEqual(controller.frameQuartzPt, expectedQuartz)
        XCTAssertEqual(controller.visibleFrameQuartzPt, expectedQuartz)
        XCTAssertEqual(publishedRects.last.flatMap { $0 }, expectedQuartz)

        // Verify OwnSurfaceSnapshot aggregation preserves sibling HUD, Settings, overlay rects & composer focus.
        let snapshotWhileVisible = ownSurfaceBox.read()
        XCTAssertEqual(snapshotWhileVisible.onboardingRectQuartzPt, expectedQuartz)
        XCTAssertEqual(snapshotWhileVisible.hudRectQuartzPt, existingHUDQuartz)
        XCTAssertEqual(snapshotWhileVisible.settingsRectQuartzPt, existingSettingsQuartz)
        XCTAssertEqual(
            snapshotWhileVisible.overlayDismissRectsQuartzPt,
            [CGRect(x: 900, y: 400, width: 24, height: 24)]
        )
        XCTAssertTrue(snapshotWhileVisible.isComposerFocused)
        XCTAssertTrue(
            snapshotWhileVisible.contains(
                quartzPointPt: CGPoint(x: expectedQuartz.midX, y: expectedQuartz.midY)
            )
        )
        XCTAssertFalse(
            snapshotWhileVisible.contains(
                quartzPointPt: CGPoint(x: 20, y: 980)
            )
        )

        // Also verify conversion using the live host CGDisplayBounds(CGMainDisplayID()).height.
        XCTAssertEqual(
            controller.frameQuartzPt(primaryScreenHeightPt: realMainDisplayHeight),
            QuartzScreenGeometry.quartzRect(
                fromAppKit: window.frame,
                primaryScreenHeightPt: realMainDisplayHeight
            )
        )

        // Dismiss clears onboardingRectQuartzPt while keeping sibling own-surface rects intact.
        controller.dismissOnboarding()
        XCTAssertFalse(controller.isWindowVisible)
        XCTAssertNil(controller.visibleFrameQuartzPt)
        XCTAssertNil(publishedRects.last ?? nil)
        XCTAssertNil(publishedSnapshots.last?.onboardingRectQuartzPt)
        XCTAssertNil(ownSurfaceBox.read().onboardingRectQuartzPt)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDQuartz)
        XCTAssertEqual(ownSurfaceBox.read().settingsRectQuartzPt, existingSettingsQuartz)
    }

    @MainActor
    func testLiveAccessibilityTreeIdentifiersLabelsAndControlRouting() throws {
        _ = NSApplication.shared

        let coordinator = RecordingOnboardingCoordinator()
        coordinator.permissionStatuses = [
            .screenRecording: false,
            .accessibility: false,
            .inputMonitoring: false,
            .microphone: false
        ]
        coordinator.hasAudioInputDevice = false
        coordinator.supportedSpeechLocales = ["ja_JP", "en_US"]
        coordinator.installedSpeechLocales = ["en_US"]
        coordinator.selectedSpeechLocale = "ja_JP"

        let controller = OnboardingWindowController(coordinator: coordinator)
        controller.dismissesOnStartWithTextOnly = false
        defer { controller.close() }

        controller.showOnboarding(
            visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 900),
            makeKey: false
        )
        let rootContent = try XCTUnwrap(controller.onboardingWindow.contentView)
        flushHostingViewLayout(rootContent)

        let nodes = collectAXNodes(in: rootContent)
        let windowNodes = collectAXNodes(in: controller.onboardingWindow)
        XCTAssertNotNil(windowNodes[OnboardingAccessibilityID.root])
        XCTAssertEqual(
            windowNodes[OnboardingAccessibilityID.startWithTextOnlyButton]?.effectiveText,
            "Start with Text Only"
        )

        // Verify root, header, checklist, and footer containers + exact accessible labels.
        XCTAssertNotNil(nodes[OnboardingAccessibilityID.root])
        XCTAssertNotNil(nodes[OnboardingAccessibilityID.header])
        XCTAssertNotNil(nodes[OnboardingAccessibilityID.checklist])
        XCTAssertNotNil(nodes[OnboardingAccessibilityID.footer])

        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.headerTitle]?.effectiveText,
            "Set Up Skydive"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.headerSubtitle]?.effectiveText,
            "Allow screen and app access so Skydive can see and help on your Mac."
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.headerReadinessBadge]?.effectiveText,
            "2 permissions needed"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.recheckReadinessButton]?.effectiveText,
            "Re-check Readiness"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.footerDefaultModelNote]?.effectiveText,
            "Starts with Apple Foundation Models on this Mac and never switches to the cloud automatically."
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.startWithTextOnlyButton]?.effectiveText,
            "Start with Text Only"
        )

        // Verify collapsed default state across all 4 checklist cards (quiet secondary detail hidden until disclosed).
        XCTAssertNotNil(nodes[OnboardingAccessibilityID.screenRecordingCard])
        XCTAssertEqual(nodes[OnboardingAccessibilityID.screenRecordingTitle]?.effectiveText, "Screen Recording")
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.screenRecordingBadge]?.effectiveText,
            "Needs permission"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.screenRecordingGuidance]?.effectiveText,
            "Lets Skydive see the active window when you ask for help."
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.screenRecordingDetailsButton]?.effectiveText,
            "Details"
        )
        XCTAssertNil(nodes[OnboardingAccessibilityID.screenRecordingDetailNote])
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.screenRecordingOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )

        XCTAssertNotNil(nodes[OnboardingAccessibilityID.accessibilityCard])
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.accessibilityTitle]?.effectiveText,
            "Accessibility & App Control"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.accessibilityBadge]?.effectiveText,
            "Needs permission"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.accessibilityGuidance]?.effectiveText,
            "Lets Skydive read controls and click or type on your behalf."
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.accessibilityDetailsButton]?.effectiveText,
            "Details"
        )
        XCTAssertNil(nodes[OnboardingAccessibilityID.accessibilityDetailNote])
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.accessibilityOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )

        XCTAssertNotNil(nodes[OnboardingAccessibilityID.inputMonitoringCard])
        XCTAssertEqual(nodes[OnboardingAccessibilityID.inputMonitoringTitle]?.effectiveText, "Input Monitoring")
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.inputMonitoringBadge]?.effectiveText,
            "Not granted"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.inputMonitoringGuidance]?.effectiveText,
            "Optional shortcut support for stopping tasks from the keyboard in any app."
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.inputMonitoringDetailsButton]?.effectiveText,
            "Details"
        )
        XCTAssertNil(nodes[OnboardingAccessibilityID.inputMonitoringDetailNote])
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.inputMonitoringOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )

        XCTAssertNotNil(nodes[OnboardingAccessibilityID.voiceAndSpeechPacksCard])
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.voiceAndSpeechPacksTitle]?.effectiveText,
            "Voice & On-Device Speech Packs"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.voiceAndSpeechPacksBadge]?.effectiveText,
            "No microphone"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.voiceAndSpeechPacksGuidance]?.effectiveText,
            "Optional spoken commands recognized on this Mac."
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.voiceAndSpeechPacksDetailsButton]?.effectiveText,
            "Details"
        )
        XCTAssertNil(nodes[OnboardingAccessibilityID.voiceAndSpeechPacksDetailNote])
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.voiceAndSpeechPacksOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.speechLocaleChip("ja_JP")]?.effectiveText,
            "Japanese · Not installed"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.speechLocaleChip("en_US")]?.effectiveText,
            "English · Installed"
        )
        XCTAssertEqual(
            nodes[OnboardingAccessibilityID.installSpeechPackButton]?.effectiveText,
            "Install Speech Pack"
        )

        // Disclose per-card Details via live AXPress and verify technical guidance + optional controls appear.
        try pressAXButton(withID: OnboardingAccessibilityID.screenRecordingDetailsButton, in: rootContent)
        try pressAXButton(withID: OnboardingAccessibilityID.accessibilityDetailsButton, in: rootContent)
        try pressAXButton(withID: OnboardingAccessibilityID.inputMonitoringDetailsButton, in: rootContent)
        try pressAXButton(withID: OnboardingAccessibilityID.voiceAndSpeechPacksDetailsButton, in: rootContent)

        flushHostingViewLayout(rootContent)
        let expandedNodes = collectAXNodes(in: rootContent)
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.screenRecordingDetailsButton]?.effectiveText,
            "Hide Details"
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.accessibilityDetailsButton]?.effectiveText,
            "Hide Details"
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.inputMonitoringDetailsButton]?.effectiveText,
            "Hide Details"
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.voiceAndSpeechPacksDetailsButton]?.effectiveText,
            "Hide Details"
        )

        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.screenRecordingGuidance]?.effectiveText?.contains("Finder"),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.screenRecordingDetailNote]?.effectiveText?.contains("Finder"),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.screenRecordingDetailNote]?.effectiveText?.contains(
                SystemReadinessChecklistDescriptor.staleGrantGuidance
            ),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.accessibilityGuidance]?.effectiveText?.contains("macOS 27.3"),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.accessibilityDetailNote]?.effectiveText?.contains("System & App Protection Override"),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.accessibilityDetailNote]?.effectiveText?.contains(
                SystemReadinessChecklistDescriptor.staleGrantGuidance
            ),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.inputMonitoringGuidance]?.effectiveText?.contains("Esc×2"),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.inputMonitoringDetailNote]?.effectiveText?.contains("HUD Stop"),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.inputMonitoringDetailNote]?.effectiveText?.contains(
                SystemReadinessChecklistDescriptor.staleGrantGuidance
            ),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.inputMonitoringOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.voiceAndSpeechPacksDetailNote]?.effectiveText?.contains("Start with Text Only"),
            true
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.speechLocaleChip("ja_JP")]?.effectiveText,
            "Japanese · Not installed"
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.speechLocaleChip("en_US")]?.effectiveText,
            "English · Installed"
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.installSpeechPackButton]?.effectiveText,
            "Install Speech Pack"
        )
        XCTAssertEqual(
            expandedNodes[OnboardingAccessibilityID.voiceAndSpeechPacksOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )

        // Exercise every button via fresh live AXPress lookups and verify exact SessionCoordinating dispatch.
        try pressAXButton(withID: OnboardingAccessibilityID.recheckReadinessButton, in: rootContent)
        XCTAssertEqual(coordinator.refreshReadinessCount, 1)

        try pressAXButton(withID: OnboardingAccessibilityID.screenRecordingOpenSettingsButton, in: rootContent)
        try pressAXButton(withID: OnboardingAccessibilityID.accessibilityOpenSettingsButton, in: rootContent)
        try pressAXButton(withID: OnboardingAccessibilityID.inputMonitoringOpenSettingsButton, in: rootContent)
        try pressAXButton(withID: OnboardingAccessibilityID.voiceAndSpeechPacksOpenSettingsButton, in: rootContent)
        XCTAssertEqual(
            coordinator.openedSettingsTargets,
            [
                .permission(.screenRecording),
                .permission(.accessibility),
                .permission(.inputMonitoring),
                .permission(.microphone)
            ]
        )

        try pressAXButton(withID: OnboardingAccessibilityID.installSpeechPackButton, in: rootContent)
        XCTAssertEqual(coordinator.requestedSpeechPackLocales, ["ja_JP"])
        XCTAssertEqual(coordinator.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))

        // Inline canonical §6.2 banner renders non-modally inside Onboarding when speech pack install fails.
        flushHostingViewLayout(rootContent)
        let bannerNodes = collectAXNodes(in: rootContent)
        XCTAssertNotNil(bannerNodes["hud.stateBanner"])
        XCTAssertEqual(bannerNodes["banner.title"]?.effectiveText, "On-Device Speech Pack Required (ja_JP)")

        // Selecting an already-installed speech locale hides Install Speech Pack.
        try pressAXButton(withID: OnboardingAccessibilityID.speechLocaleChip("en_US"), in: rootContent)
        XCTAssertEqual(coordinator.selectedSpeechLocale, "en_US")
        flushHostingViewLayout(rootContent)
        let postLocaleNodes = collectAXNodes(in: rootContent)
        XCTAssertNil(postLocaleNodes[OnboardingAccessibilityID.installSpeechPackButton])

        // Collapsing Input Monitoring Details hides its secondary note while keeping its inline settings button visible.
        try pressAXButton(withID: OnboardingAccessibilityID.inputMonitoringDetailsButton, in: rootContent)
        flushHostingViewLayout(rootContent)
        let recollapsedNodes = collectAXNodes(in: rootContent)
        XCTAssertEqual(
            recollapsedNodes[OnboardingAccessibilityID.inputMonitoringDetailsButton]?.effectiveText,
            "Details"
        )
        XCTAssertNil(recollapsedNodes[OnboardingAccessibilityID.inputMonitoringDetailNote])
        XCTAssertEqual(
            recollapsedNodes[OnboardingAccessibilityID.inputMonitoringOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )

        // Command+D key equivalent toggles modality on OnboardingWindow just like SkydiveHUDPanel.
        let cmdDEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: controller.onboardingWindow.windowNumber,
                context: nil,
                characters: "d",
                charactersIgnoringModifiers: "d",
                isARepeat: false,
                keyCode: 2
            )
        )
        XCTAssertTrue(controller.onboardingWindow.performKeyEquivalent(with: cmdDEvent))
        XCTAssertEqual(coordinator.toggleModalityCount, 1)
        XCTAssertEqual(coordinator.inputModality, .voice)

        // Start with Text Only deterministically resets to .idle + Text Mode.
        try pressAXButton(withID: OnboardingAccessibilityID.startWithTextOnlyButton, in: rootContent)
        XCTAssertEqual(coordinator.startWithTextOnlyCount, 1)
        XCTAssertTrue(coordinator.hasCompletedInitialOnboarding)
        XCTAssertEqual(coordinator.inputModality, .text)
        XCTAssertEqual(coordinator.sessionState, .idle)

        // Also verify direct-hosted SystemReadinessChecklistView AX bridge keeps identical disclosure parity.
        coordinator.selectedSpeechLocale = "ja_JP"
        let directWindow = makeHostedWindow(
            rootView: SystemReadinessChecklistView(coordinator: coordinator),
            size: NSSize(width: 660, height: 680)
        )
        defer { directWindow.close() }
        let directContent = try XCTUnwrap(directWindow.contentView)
        flushHostingViewLayout(directContent)
        let directCollapsed = collectAXNodes(in: directContent)
        XCTAssertEqual(directCollapsed[OnboardingAccessibilityID.headerTitle]?.effectiveText, "Set Up Skydive")
        XCTAssertEqual(directCollapsed[OnboardingAccessibilityID.voiceAndSpeechPacksDetailsButton]?.effectiveText, "Details")
        XCTAssertNil(directCollapsed[OnboardingAccessibilityID.voiceAndSpeechPacksDetailNote])
        XCTAssertEqual(
            directCollapsed[OnboardingAccessibilityID.speechLocaleChip("ja_JP")]?.effectiveText,
            "Japanese · Not installed"
        )
        XCTAssertEqual(
            directCollapsed[OnboardingAccessibilityID.installSpeechPackButton]?.effectiveText,
            "Install Speech Pack"
        )
        try pressAXButton(withID: OnboardingAccessibilityID.voiceAndSpeechPacksDetailsButton, in: directContent)
        flushHostingViewLayout(directContent)
        let directExpanded = collectAXNodes(in: directContent)
        XCTAssertEqual(
            directExpanded[OnboardingAccessibilityID.voiceAndSpeechPacksDetailsButton]?.effectiveText,
            "Hide Details"
        )
        XCTAssertNotNil(directExpanded[OnboardingAccessibilityID.voiceAndSpeechPacksDetailNote])
        XCTAssertEqual(
            directExpanded[OnboardingAccessibilityID.speechLocaleChip("ja_JP")]?.effectiveText,
            "Japanese · Not installed"
        )
        XCTAssertEqual(
            directExpanded[OnboardingAccessibilityID.installSpeechPackButton]?.effectiveText,
            "Install Speech Pack"
        )
    }

    @MainActor
    func testOnboardingByteProgressPreservesStartWithTextOnlyButtonVisibleAndFunctional() throws {
        _ = NSApplication.shared

        let coordinator = RecordingOnboardingCoordinator()
        coordinator.permissionStatuses = [
            .screenRecording: true,
            .accessibility: true,
            .inputMonitoring: false,
            .microphone: false
        ]
        coordinator.hasAudioInputDevice = true
        coordinator.supportedSpeechLocales = ["ja_JP", "en_US"]
        coordinator.installedSpeechLocales = []
        coordinator.selectedSpeechLocale = "ja_JP"
        coordinator.speechPackInstallProgressByLocale["ja_JP"] = SpeechLocaleInstallProgress(
            localeIdentifier: "ja_JP",
            phase: .downloading,
            completedBytes: 14_200_000,
            totalBytes: 48_000_000,
            fractionCompleted: 0.30
        )

        // Verify descriptor keeps Start with Text Only enabled and disables duplicate install clicks.
        let downloadingDescriptor = SystemReadinessChecklistDescriptor.resolve(from: coordinator)
        XCTAssertTrue(downloadingDescriptor.isStartWithTextOnlyEnabled)
        let downloadingVoiceItem = try XCTUnwrap(downloadingDescriptor.item(.voiceAndSpeechPacks))
        XCTAssertTrue(downloadingVoiceItem.isSelectedSpeechPackInstalling)
        let jaStatus = try XCTUnwrap(downloadingVoiceItem.speechLocaleStatuses.first { $0.localeIdentifier == "ja_JP" })
        XCTAssertEqual(jaStatus.installProgressLabel, "Downloading (14.2 MB / 48.0 MB — 30%)")
        XCTAssertFalse(jaStatus.canInstall)

        // Mount SwiftUI SystemReadinessChecklistView directly and verify live AX nodes during active download.
        let checklistHostWindow = makeHostedWindow(
            rootView: SystemReadinessChecklistView(coordinator: coordinator),
            size: NSSize(width: 660, height: 680)
        )
        defer { checklistHostWindow.close() }
        let checklistContent = try XCTUnwrap(checklistHostWindow.contentView)
        flushHostingViewLayout(checklistContent)
        let downloadingNodes = collectAXNodes(in: checklistContent)
        XCTAssertEqual(
            downloadingNodes[OnboardingAccessibilityID.speechLocaleInstallProgress("ja_JP")]?.effectiveText,
            "Downloading (14.2 MB / 48.0 MB — 30%)"
        )
        let startBtnDownloading = try XCTUnwrap(
            downloadingNodes[OnboardingAccessibilityID.startWithTextOnlyButton]
        )
        XCTAssertEqual(startBtnDownloading.effectiveText, "Start with Text Only")

        // Failed download shows inline error + re-enables retry while Start with Text Only stays enabled.
        coordinator.speechPackInstallProgressByLocale["ja_JP"] = SpeechLocaleInstallProgress(
            localeIdentifier: "ja_JP",
            phase: .failed,
            errorDescription: "Offline"
        )
        flushHostingViewLayout(checklistContent)
        let failedNodes = collectAXNodes(in: checklistContent)
        XCTAssertEqual(
            failedNodes[OnboardingAccessibilityID.speechLocaleInstallProgress("ja_JP")]?.effectiveText,
            "Install Failed (Offline)"
        )
        try pressAXButton(withID: OnboardingAccessibilityID.installSpeechPackButton, in: checklistContent)
        XCTAssertEqual(coordinator.requestedSpeechPackLocales, ["ja_JP"])

        // Verify Start with Text Only works live during OnboardingWindowController presentation.
        coordinator.speechPackInstallProgressByLocale["ja_JP"] = SpeechLocaleInstallProgress(
            localeIdentifier: "ja_JP",
            phase: .downloading,
            completedBytes: 24_000_000,
            totalBytes: 48_000_000,
            fractionCompleted: 0.50
        )
        let controller = OnboardingWindowController(coordinator: coordinator)
        defer { controller.close() }
        controller.showOnboarding(
            visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 900),
            makeKey: false
        )
        let windowContent = try XCTUnwrap(controller.onboardingWindow.contentView)
        try pressAXButton(withID: OnboardingAccessibilityID.startWithTextOnlyButton, in: windowContent)
        XCTAssertEqual(coordinator.startWithTextOnlyCount, 1)
        XCTAssertTrue(coordinator.hasCompletedInitialOnboarding)
        XCTAssertEqual(coordinator.inputModality, .text)
        XCTAssertEqual(coordinator.sessionState, .idle)
    }

    @MainActor
    func testMicrophoneGrantButtonRendersOnlyForNotDeterminedAndInvokesSessionCoordinatingRequestOnceOnTap() async throws {
        _ = NSApplication.shared

        let coordinator = RecordingOnboardingCoordinator()
        coordinator.hasAudioInputDevice = true

        // 1. `.authorized`, `.denied`, and `.restricted` MUST hide both Onboarding & Settings Tab 1 grant buttons.
        for state in [MicrophoneAuthorizationState.authorized, .denied, .restricted] {
            coordinator.microphoneAuthorizationStateOverride = state
            coordinator.permissionStatuses[.microphone] = (state == .authorized)

            let onboardingDesc = SystemReadinessChecklistDescriptor.resolve(from: coordinator)
            XCTAssertFalse(onboardingDesc.showsGrantMicrophoneAccessButton)
            XCTAssertFalse(onboardingDesc.item(.voiceAndSpeechPacks)?.showsGrantMicrophoneAccessButton ?? true)

            let permissionsDesc = PermissionsSettingsTabDescriptor.resolve(from: coordinator)
            XCTAssertFalse(permissionsDesc.showsGrantMicrophoneAccessButton)
            XCTAssertFalse(permissionsDesc.permissionRows.first { $0.kind == .microphone }?.showsGrantMicrophoneAccessButton ?? true)

            let onboardingWindow = makeHostedWindow(
                rootView: SystemReadinessChecklistView(coordinator: coordinator),
                size: NSSize(width: 660, height: 680)
            )
            let permissionsWindow = makeHostedWindow(
                rootView: PermissionsSettingsTabView(coordinator: coordinator),
                size: NSSize(width: 780, height: 620)
            )
            defer {
                onboardingWindow.close()
                permissionsWindow.close()
            }

            if let obContent = onboardingWindow.contentView {
                flushHostingViewLayout(obContent)
                XCTAssertNil(collectAXNodes(in: obContent)[OnboardingAccessibilityID.grantMicrophoneAccessButton])
            }
            if let permContent = permissionsWindow.contentView {
                flushHostingViewLayout(permContent)
                XCTAssertNil(collectAXNodes(in: permContent)["settings.permissions.grantMicrophoneAccess"])
            }
        }

        // 2. Canonical §6.2 HUD `.paused(.permissionRevoked(.microphone))` banner controls remain completely untouched.
        let hudLayout = SkydiveHUDLayoutDescriptor.resolve(
            sessionState: .paused(.permissionRevoked(.microphone)),
            inputModality: .voice,
            actionSpeedProfile: .balanced,
            provenanceBadge: .appleFoundationModelsDefault,
            isTurnInspectorPresented: false,
            hasActiveOverlays: false
        )
        XCTAssertEqual(hudLayout.hudPillLabel, "Paused: Permission Needed")
        XCTAssertEqual(hudLayout.bannerDescriptor?.title, "Microphone Access Required")
        XCTAssertEqual(hudLayout.bannerDescriptor?.controlLabels, ["Open Privacy Settings", "Resume"])

        // 3. `.notDetermined` shows `Grant Microphone Access` in Onboarding and invokes request once on tap.
        coordinator.microphoneAuthorizationStateOverride = .notDetermined
        coordinator.permissionStatuses[.microphone] = false
        coordinator.nextMicrophonePermissionGrantResult = true
        coordinator.requestMicrophonePermissionCallCount = 0

        let onboardingWindow = makeHostedWindow(
            rootView: SystemReadinessChecklistView(coordinator: coordinator),
            size: NSSize(width: 660, height: 680)
        )
        defer { onboardingWindow.close() }
        let obContent = try XCTUnwrap(onboardingWindow.contentView)
        flushHostingViewLayout(obContent)
        let obNodes = collectAXNodes(in: obContent)
        let obGrant = try XCTUnwrap(obNodes[OnboardingAccessibilityID.grantMicrophoneAccessButton])
        XCTAssertEqual(obGrant.effectiveText, "Grant Microphone Access")
        XCTAssertEqual(
            obNodes[OnboardingAccessibilityID.voiceAndSpeechPacksOpenSettingsButton]?.effectiveText,
            "Open Privacy Settings"
        )
        XCTAssertTrue(obGrant.element.accessibilityPerformPress())
        await waitUntil { coordinator.requestMicrophonePermissionCallCount == 1 }
        XCTAssertEqual(coordinator.requestMicrophonePermissionCallCount, 1)
        XCTAssertEqual(coordinator.microphoneAuthorizationState, .authorized)
        flushHostingViewLayout(obContent)
        let postGrantObNodes = collectAXNodes(in: obContent)
        XCTAssertNil(postGrantObNodes[OnboardingAccessibilityID.grantMicrophoneAccessButton])
        XCTAssertNil(postGrantObNodes[OnboardingAccessibilityID.voiceAndSpeechPacksOpenSettingsButton])

        // 4. `.notDetermined` shows `Grant Microphone Access` in Settings Tab 1 and invokes request once on tap.
        coordinator.microphoneAuthorizationStateOverride = .notDetermined
        coordinator.permissionStatuses[.microphone] = false
        coordinator.nextMicrophonePermissionGrantResult = false
        coordinator.requestMicrophonePermissionCallCount = 0

        let permissionsWindow = makeHostedWindow(
            rootView: PermissionsSettingsTabView(coordinator: coordinator),
            size: NSSize(width: 780, height: 620)
        )
        defer { permissionsWindow.close() }
        let permContent = try XCTUnwrap(permissionsWindow.contentView)
        flushHostingViewLayout(permContent)
        let permNodes = collectAXNodes(in: permContent)
        let permGrant = try XCTUnwrap(permNodes["settings.permissions.grantMicrophoneAccess"])
        XCTAssertEqual(permGrant.effectiveText, "Grant Microphone Access")
        XCTAssertTrue(permGrant.element.accessibilityPerformPress())
        await waitUntil { coordinator.requestMicrophonePermissionCallCount == 1 }
        XCTAssertEqual(coordinator.requestMicrophonePermissionCallCount, 1)
        XCTAssertEqual(coordinator.microphoneAuthorizationState, .denied)
        flushHostingViewLayout(permContent)
        XCTAssertNil(collectAXNodes(in: permContent)["settings.permissions.grantMicrophoneAccess"])
    }

    // MARK: - View & AX Inspection Helpers

    @MainActor
    private func makeHostedWindow<V: View>(rootView: V, size: NSSize) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.orderFront(nil)
        return window
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<50 {
            if condition() {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
            await Task.yield()
        }
    }

    @MainActor
    private func flushHostingViewLayout(_ rootContent: NSView) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        rootContent.needsLayout = true
        rootContent.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func pressAXButton(withID identifier: String, in rootContent: NSView) throws {
        flushHostingViewLayout(rootContent)
        let nodes = collectAXNodes(in: rootContent)
        let target = try XCTUnwrap(
            nodes[identifier],
            "Expected live AX button with identifier '\(identifier)'"
        )
        XCTAssertTrue(
            target.element.accessibilityPerformPress(),
            "Expected accessibilityPerformPress() to succeed on '\(identifier)'"
        )
    }

    @MainActor
    private func collectAXNodes(in root: Any) -> [String: AXNodeSnapshot] {
        var table: [String: AXNodeSnapshot] = [:]
        var visited: Set<ObjectIdentifier> = []
        visitAXNode(root, visited: &visited, into: &table)
        return table
    }

    @MainActor
    private func visitAXNode(
        _ raw: Any,
        visited: inout Set<ObjectIdentifier>,
        into table: inout [String: AXNodeSnapshot]
    ) {
        let objectID = ObjectIdentifier(raw as AnyObject)
        guard visited.insert(objectID).inserted else {
            return
        }

        if let element = raw as? (any NSAccessibilityProtocol) {
            let rawIdentifier: String? = element.accessibilityIdentifier()
            if let identifier = rawIdentifier, !identifier.isEmpty {
                let role: NSAccessibility.Role? = element.accessibilityRole()
                let snapshot: AXNodeSnapshot = AXNodeSnapshot(
                    identifier: identifier,
                    role: role,
                    label: element.accessibilityLabel(),
                    title: element.accessibilityTitle(),
                    valueString: element.accessibilityValue() as? String,
                    element: element
                )
                if let existing = table[identifier] {
                    let isInteractive = (role == .button || role == .textField || role == .checkBox || role == .textArea)
                    let existingInteractive = (
                        existing.role == .button
                        || existing.role == .textField
                        || existing.role == .checkBox
                        || existing.role == .textArea
                    )
                    if !existingInteractive && isInteractive {
                        table[identifier] = snapshot
                    } else if existing.effectiveText == nil && snapshot.effectiveText != nil {
                        table[identifier] = snapshot
                    }
                } else {
                    table[identifier] = snapshot
                }
            }

            if let children = element.accessibilityChildren() {
                for child in children {
                    visitAXNode(child, visited: &visited, into: &table)
                }
            }
            if let contents = element.accessibilityContents() {
                for item in contents {
                    visitAXNode(item, visited: &visited, into: &table)
                }
            }
        }

        if let nsView = raw as? NSView {
            for subview in nsView.subviews {
                visitAXNode(subview, visited: &visited, into: &table)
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
