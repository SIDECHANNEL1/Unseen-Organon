import AppKit
import CoreGraphics
import Observation
import SkydiveCore
import SkydiveOrchestrator
import SkydiveUI
import XCTest

@MainActor
@Observable
private final class RecordingSessionCoordinator: SessionCoordinating {
    var sessionState: SessionState = .idle
    var inputModality: InputModality = .text
    var actionSpeedProfile: ActionSpeedProfile = .balanced
    var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    var transcriptEntries: [TranscriptEntry] = []
    var turnInspectorEntries: [TurnInspectorEntry] = []
    var isTurnInspectorPresented: Bool = false
    var hasActiveOverlays: Bool = false

    var hasCompletedInitialOnboarding: Bool = true
    var permissionStatuses: [PermissionKind: Bool] = [:]
    var supportedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var installedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var selectedSpeechLocale: String = "ja_JP"
    var hasAudioInputDevice: Bool = true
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

    var submittedTexts: [String] = []
    var composerHoldCalls: [(isFocused: Bool, hasActiveTyping: Bool)] = []
    var toggleModalityCount: Int = 0
    var micMuteCalls: [Bool] = []
    var stopCount: Int = 0
    var resumeCount: Int = 0
    var resumeMutedCount: Int = 0
    var clearAnnotationsCount: Int = 0
    var handledInlineControls: [InlineControlID] = []

    func submitUserText(_ text: String) {
        submittedTexts.append(text)
    }

    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {
        composerHoldCalls.append((isFocused, hasActiveTyping))
    }

    func toggleInputModality() {
        toggleModalityCount += 1
        inputModality = inputModality.toggled
    }

    func setMicMuted(_ muted: Bool) {
        micMuteCalls.append(muted)
        sessionState = muted ? .muted : .listening
    }

    func setActionSpeedProfile(_ profile: ActionSpeedProfile) {
        actionSpeedProfile = profile
    }

    func stopSession() {
        stopCount += 1
        sessionState = .stopped
    }

    func resumeSession() {
        resumeCount += 1
        sessionState = .acting
    }

    func resumeTaskOnlyMuted() {
        resumeMutedCount += 1
        sessionState = .acting
    }

    func clearAnnotations() {
        clearAnnotationsCount += 1
        hasActiveOverlays = false
    }

    func handleInlineControl(_ control: InlineControlID) {
        handledInlineControls.append(control)
    }

    func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}
    func requestSpeechPackInstall(locale: String) {}
    func startWithTextOnly() {}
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

final class HUDPanelAndInspectorTests: XCTestCase {
    @MainActor
    func testHUDPanelIsNonActivatingOpaqueZeroBlurAndPreservesTargetKeyWindow() {
        let targetWindow = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        targetWindow.isReleasedWhenClosed = false
        defer { targetWindow.close() }
        targetWindow.makeKeyAndOrderFront(nil)
        let targetBecameKey = targetWindow.isKeyWindow

        let coordinator = RecordingSessionCoordinator()
        let hudPanel = SkydiveHUDPanel(coordinator: coordinator)
        defer { hudPanel.close() }

        XCTAssertTrue(hudPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(hudPanel.styleMask.contains(.borderless))
        XCTAssertTrue(hudPanel.isFloatingPanel)
        XCTAssertEqual(hudPanel.level, SkydiveHUDPanel.hudWindowLevel)
        XCTAssertEqual(hudPanel.level, NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
        XCTAssertGreaterThan(hudPanel.level.rawValue, SkydiveOverlayWindow.overlayWindowLevel.rawValue)
        XCTAssertTrue(hudPanel.becomesKeyOnlyIfNeeded)
        XCTAssertFalse(hudPanel.hidesOnDeactivate)
        XCTAssertTrue(hudPanel.canBecomeKey)
        XCTAssertFalse(hudPanel.canBecomeMain)
        XCTAssertTrue(hudPanel.isOpaque)
        XCTAssertEqual(hudPanel.backgroundColor.alphaComponent, 1.0, accuracy: 0.0001)

        hudPanel.showHUD(visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 875))
        XCTAssertTrue(hudPanel.isVisible)
        XCTAssertFalse(hudPanel.isKeyWindow)
        if targetBecameKey {
            XCTAssertTrue(targetWindow.isKeyWindow, "Ordering front nonactivating HUD must preserve target keyWindow")
        }

        // Root hosting view must NOT request key status on button clicks, while composer text view DOES when clicked.
        XCTAssertEqual(hudPanel.contentView?.needsPanelToBecomeKey, false)
        XCTAssertEqual(hudPanel.composerState.draftText, "")
        XCTAssertEqual(hudPanel.composerState.composerTypingState, .inactive)
        hudPanel.contentView?.layoutSubtreeIfNeeded()
        if let rootContent = hudPanel.contentView {
            XCTAssertFalse(
                containsBlurEffectView(in: rootContent),
                "HUD view hierarchy must contain zero translucent blur views"
            )
            if let composerTextView = findSubview(ofType: IMETextComposerTextView.self, in: rootContent) {
                XCTAssertTrue(composerTextView.needsPanelToBecomeKey)
            }
        }
    }

    @MainActor
    func testHUDPanelTopSnapCornersQuartzFrameConversionAndOwnSurfacePublishing() {
        let visibleScreen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        XCTAssertEqual(SkydiveHUDPanel.primaryDisplayHeightPt(), primaryHeight)

        let ownSurfaceBox = OwnSurfaceBox(
            initialSnapshot: OwnSurfaceSnapshot(
                settingsRectQuartzPt: CGRect(x: 80, y: 120, width: 600, height: 420)
            )
        )
        let coordinator = RecordingSessionCoordinator()
        let panel = SkydiveHUDPanel(
            coordinator: coordinator,
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 150),
            ownSurfaceBox: ownSurfaceBox
        )
        defer { panel.close() }

        var publishedQuartzRects: [CGRect?] = []
        var publishedSnapshots: [OwnSurfaceSnapshot] = []
        var minimisedCount = 0
        panel.onQuartzFrameChanged = { publishedQuartzRects.append($0) }
        panel.onOwnSurfaceChanged = { publishedSnapshots.append($0) }
        panel.onMinimised = { minimisedCount += 1 }

        // 1. Top Left snap
        panel.snap(to: .topLeft, visibleScreenFrameAppKit: visibleScreen, edgeInsetPt: 16)
        XCTAssertEqual(panel.snapCorner, .topLeft)
        XCTAssertEqual(panel.frame, CGRect(x: 16, y: 709, width: 700, height: 150))
        XCTAssertEqual(
            panel.frameQuartzPt,
            QuartzScreenGeometry.quartzRect(fromAppKit: panel.frame, primaryScreenHeightPt: primaryHeight)
        )

        // 2. Top Center snap
        panel.snap(to: .topCenter, visibleScreenFrameAppKit: visibleScreen, edgeInsetPt: 16)
        XCTAssertEqual(panel.snapCorner, .topCenter)
        XCTAssertEqual(panel.frame, CGRect(x: 370, y: 709, width: 700, height: 150))

        // 3. Top Right snap + showHUD publishes live Quartz rect while preserving sibling settingsRectQuartzPt
        panel.showHUD(corner: .topRight, visibleScreenFrameAppKit: visibleScreen)
        XCTAssertEqual(panel.snapCorner, .topRight)
        XCTAssertEqual(panel.frame, CGRect(x: 724, y: 709, width: 700, height: 150))
        let expectedQuartzRect = QuartzScreenGeometry.quartzRect(
            fromAppKit: CGRect(x: 724, y: 709, width: 700, height: 150),
            primaryScreenHeightPt: primaryHeight
        )
        XCTAssertEqual(panel.frameQuartzPt, expectedQuartzRect)
        XCTAssertEqual(panel.visibleFrameQuartzPt, expectedQuartzRect)
        XCTAssertEqual(publishedQuartzRects.last.flatMap { $0 }, expectedQuartzRect)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, expectedQuartzRect)
        XCTAssertEqual(
            ownSurfaceBox.read().settingsRectQuartzPt,
            CGRect(x: 80, y: 120, width: 600, height: 420)
        )

        // 4. Minimise clears active visible HUD rect from OwnSurfaceSnapshot so hidden HUD does not swallow clicks
        panel.minimiseHUD()
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.visibleFrameQuartzPt)
        XCTAssertEqual(minimisedCount, 1)
        XCTAssertNil(ownSurfaceBox.read().hudRectQuartzPt)
        XCTAssertNil(publishedSnapshots.last?.hudRectQuartzPt)
    }

    @MainActor
    func testCommandDKeyEquivalentOnHUDPanelTogglesInputModality() throws {
        let coordinator = RecordingSessionCoordinator()
        let panel = SkydiveHUDPanel(coordinator: coordinator)
        defer { panel.close() }

        XCTAssertEqual(coordinator.inputModality, .text)
        let cmdDEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "d",
                charactersIgnoringModifiers: "d",
                isARepeat: false,
                keyCode: 2
            )
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdDEvent))
        XCTAssertEqual(coordinator.inputModality, .voice)
        XCTAssertEqual(coordinator.toggleModalityCount, 1)
    }

    @MainActor
    func testHUDPanelYieldsTemporaryKeyFocusAfterComposerReturnSubmitWithoutFlickeringOwnSurfaceRect() throws {
        let targetWindow = NSWindow(
            contentRect: NSRect(x: 180, y: 180, width: 500, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        targetWindow.isReleasedWhenClosed = false
        defer { targetWindow.close() }

        let draftTextView = NSTextView(frame: NSRect(x: 16, y: 16, width: 468, height: 280))
        draftTextView.string = "下書きテスト"
        draftTextView.setSelectedRange(NSRange(location: 6, length: 0))
        targetWindow.contentView?.addSubview(draftTextView)
        _ = targetWindow.makeFirstResponder(draftTextView)
        targetWindow.makeKeyAndOrderFront(nil)
        let targetBecameKey = targetWindow.isKeyWindow

        let ownSurfaceBox = OwnSurfaceBox(initialSnapshot: .empty)
        let coordinator = RecordingSessionCoordinator()
        let hudPanel = SkydiveHUDPanel(
            coordinator: coordinator,
            ownSurfaceBox: ownSurfaceBox
        )
        defer { hudPanel.close() }

        hudPanel.showHUD(visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1_440, height: 875))
        hudPanel.contentView?.layoutSubtreeIfNeeded()

        let rootContent = try XCTUnwrap(hudPanel.contentView)
        let composerTextView = try XCTUnwrap(
            findSubview(ofType: IMETextComposerTextView.self, in: rootContent),
            "Expected mounted IMETextComposerTextView inside SkydiveHUDPanel"
        )

        var publishedQuartzRectsDuringSubmit: [CGRect?] = []
        var yieldCallbackCount = 0
        hudPanel.onDidYieldTemporaryKeyFocus = {
            yieldCallbackCount += 1
        }

        // 1. Focus HUD composer as in T3 Trial A non-activating click.
        hudPanel.makeKey()
        XCTAssertTrue(hudPanel.makeFirstResponder(composerTextView))
        XCTAssertTrue(hudPanel.isComposerFocused)
        XCTAssertTrue(ownSurfaceBox.read().isComposerFocused)

        // 2. Active Japanese IME marked text ("ちゅうしゃくをけして"): Return confirms marked state without submitting or yielding.
        composerTextView.setMarkedText(
            "ちゅうしゃくをけして",
            selectedRange: NSRange(location: 10, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(composerTextView.hasMarkedText())

        let returnEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: hudPanel.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            )
        )
        composerTextView.keyDown(with: returnEvent)
        XCTAssertTrue(coordinator.submittedTexts.isEmpty)
        XCTAssertEqual(hudPanel.keyYieldCount, 0)
        XCTAssertTrue(hudPanel.isComposerFocused)

        // 3. Commit Japanese text ("注釈を消して"), then press unmodified Return (keyCode == 36).
        composerTextView.insertText(
            "注釈を消して",
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertFalse(composerTextView.hasMarkedText())
        XCTAssertEqual(composerTextView.string, "注釈を消して")

        hudPanel.onQuartzFrameChanged = { rect in
            publishedQuartzRectsDuringSubmit.append(rect)
        }
        composerTextView.keyDown(with: returnEvent)

        // 4. Verify submission, temporary key-focus yield, uninterrupted HUD visibility, and target draft/caret retention.
        XCTAssertEqual(coordinator.submittedTexts, ["注釈を消して"])
        XCTAssertEqual(composerTextView.string, "")
        XCTAssertFalse(hudPanel.isComposerFocused)
        XCTAssertTrue(hudPanel.isVisible)
        XCTAssertFalse(hudPanel.isKeyWindow)
        XCTAssertEqual(hudPanel.keyYieldCount, 1)
        XCTAssertEqual(yieldCallbackCount, 1)
        XCTAssertFalse(ownSurfaceBox.read().isComposerFocused)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, hudPanel.visibleFrameQuartzPt)
        XCTAssertTrue(
            publishedQuartzRectsDuringSubmit.allSatisfy { $0 != nil },
            "Post-submit key yield must never momentarily publish a nil hudRectQuartzPt"
        )

        if targetBecameKey {
            XCTAssertTrue(targetWindow.isKeyWindow, "Post-submit key yield must restore target keyWindow")
        }
        XCTAssertTrue(targetWindow.firstResponder === draftTextView)
        XCTAssertEqual(draftTextView.string, "下書きテスト")
        XCTAssertEqual(draftTextView.selectedRange(), NSRange(location: 6, length: 0))
    }

    @MainActor
    func testProvenanceStripAndFiveTurnPayloadInspectorDecodeRulesCandidatesAndROIPNG() throws {
        // 1. Local Apple FM Provenance Strip
        let localFields = ProvenanceStripView.describe(.appleFoundationModelsDefault)
        XCTAssertEqual(
            localFields.orderedDisplayFields,
            [
                "Brain: Apple FM -> This Mac",
                "Payer: Local Hardware",
                "Sent: 0 bytes external",
                "Motor: Local Mac (AX + CGEvent)"
            ]
        )
        XCTAssertNil(localFields.externalHopWarning)

        // 2. External Provenance Strip with custom rules, ROI image, and hop warning
        let externalBadge = ProvenanceBadge(
            brainLabel: "Ollama -> 127.0.0.1:11434",
            payerLabel: "Ollama Account",
            transmittedModalities: [
                .systemPrompt,
                .customInstructions,
                .userTranscript,
                .axOcrCandidates,
                .stillImageROI
            ],
            transmitsExternally: true,
            activeCustomRuleCount: 2,
            externalHopWarning: "External: Ollama Cloud"
        )
        let externalFields = ProvenanceStripView.describe(externalBadge)
        XCTAssertEqual(externalFields.sentDisplayText, "Sent: Text + 2 Custom Rules + AX/OCR (+ROI Img)")
        XCTAssertEqual(externalFields.externalHopWarning, "External: Ollama Cloud")

        // 3. Build 7 TurnInspectorEntry records (including an in-memory 16x16 PNG on Turn 7) and verify 5-turn cap
        let pngData = try makeSolidTestPNGData(width: 16, height: 16)
        var allEntries: [TurnInspectorEntry] = []
        for turnNumber in 1...7 {
            let hasROI = (turnNumber == 7)
            let rules = (turnNumber == 7) ? ["Default note app is Notes", "Place chart legend on right"] : []
            allEntries.append(
                TurnInspectorEntry(
                    turnID: UUID(),
                    timestamp: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + turnNumber)),
                    backendBrainLabel: "Turn \(turnNumber) Brain",
                    systemContractText: "System contract v\(turnNumber)",
                    activeCustomRules: rules,
                    activeCustomRuleCount: rules.count,
                    userTranscript: "Prompt \(turnNumber)",
                    candidateRowsSent: ["#e\(turnNumber) AXButton 'Step \(turnNumber)'"],
                    imageAttached: hasROI,
                    roiImagePNG: hasROI ? pngData : nil,
                    imageDimsPx: hasROI ? CGSize(width: 16, height: 16) : nil,
                    promptTokens: 200 + turnNumber
                )
            )
        }

        let presentations = TurnPayloadInspectorView.presentations(for: allEntries)
        XCTAssertEqual(presentations.count, 5, "Inspector must cap visible turns to the last 5 turns")
        XCTAssertEqual(presentations.map(\.entry.userTranscript), [
            "Prompt 7",
            "Prompt 6",
            "Prompt 5",
            "Prompt 4",
            "Prompt 3"
        ])

        let newest = presentations[0]
        XCTAssertEqual(
            newest.entry.activeCustomRules,
            ["Default note app is Notes", "Place chart legend on right"]
        )
        XCTAssertEqual(newest.entry.candidateRowsSent, ["#e7 AXButton 'Step 7'"])
        XCTAssertNotNil(newest.decodedROIImage, "Valid roiImagePNG bytes must decode to a displayable NSImage")
        XCTAssertTrue(newest.roiStatusSummary.contains("16×16 px"))

        let withoutImage = presentations[1]
        XCTAssertNil(withoutImage.decodedROIImage)
        XCTAssertEqual(withoutImage.roiStatusSummary, "No ROI image attached")
    }

    @MainActor
    func testCanonicalSessionStateBannersAndHUDLayoutAcrossAllM1ReachableRows() {
        let nonBannerCases: [(SessionState, InputModality, String)] = [
            (.idle, .text, "Idle"),
            (.listening, .voice, "Listening"),
            (.muted, .voice, "Muted"),
            (.thinking, .text, "Thinking"),
            (.acting, .voice, "Acting"),
            (.stopped, .text, "Stopped")
        ]

        for (state, modality, expectedPill) in nonBannerCases {
            XCTAssertNil(SessionStateBannerDescriptor.resolve(for: state, modality: modality))
            let layout = SkydiveHUDLayoutDescriptor.resolve(
                sessionState: state,
                inputModality: modality,
                actionSpeedProfile: .balanced,
                provenanceBadge: .appleFoundationModelsDefault,
                isTurnInspectorPresented: false,
                hasActiveOverlays: false
            )
            XCTAssertEqual(layout.hudPillLabel, expectedPill)
            XCTAssertFalse(layout.showsHeaderResumeButton)
            XCTAssertEqual(layout.headerStopLabel, "Stop")
            XCTAssertEqual(layout.headerMinimiseLabel, "X")
        }

        // Verify Voice vs Text modality toggle, separate Mute/Unmute Mic button, and Clear Annotations visibility.
        let listeningLayout = SkydiveHUDLayoutDescriptor.resolve(
            sessionState: .listening,
            inputModality: .voice,
            actionSpeedProfile: .fast,
            provenanceBadge: .appleFoundationModelsDefault,
            isTurnInspectorPresented: false,
            hasActiveOverlays: true
        )
        XCTAssertEqual(listeningLayout.modalityToggleLabel, "Text Mode (⌘D)")
        XCTAssertEqual(listeningLayout.micMuteLabel, "Mute Mic")
        XCTAssertTrue(listeningLayout.showsClearAnnotationsButton)
        XCTAssertEqual(listeningLayout.clearAnnotationsLabel, "Clear Annotations")

        let mutedLayout = SkydiveHUDLayoutDescriptor.resolve(
            sessionState: .muted,
            inputModality: .voice,
            actionSpeedProfile: .balanced,
            provenanceBadge: .appleFoundationModelsDefault,
            isTurnInspectorPresented: false,
            hasActiveOverlays: false
        )
        XCTAssertEqual(mutedLayout.micMuteLabel, "Unmute Mic")
        XCTAssertFalse(mutedLayout.showsClearAnnotationsButton)

        let textIdleLayout = SkydiveHUDLayoutDescriptor.resolve(
            sessionState: .idle,
            inputModality: .text,
            actionSpeedProfile: .deliberate,
            provenanceBadge: .appleFoundationModelsDefault,
            isTurnInspectorPresented: false,
            hasActiveOverlays: false
        )
        XCTAssertEqual(textIdleLayout.modalityToggleLabel, "Voice Mode (⌘D)")
        XCTAssertNil(textIdleLayout.micMuteLabel)

        // Verify all M1-reachable paused banners, exact control labels, and conditional Header [ Resume ] visibility.
        struct ExpectedBannerRow {
            let state: SessionState
            let pill: String
            let title: String
            let controls: [String]
            let showsHeaderResume: Bool
        }

        let pausedRows: [ExpectedBannerRow] = [
            ExpectedBannerRow(
                state: .paused(.manualTakeover),
                pill: "Paused: Takeover",
                title: "Manual input detected — task paused.",
                controls: ["Resume", "Stop"],
                showsHeaderResume: true
            ),
            ExpectedBannerRow(
                state: .paused(.modelChanged),
                pill: "Paused: Model Changed",
                title: "Model changed — review destination, then resume.",
                controls: ["Resume", "Stop"],
                showsHeaderResume: true
            ),
            ExpectedBannerRow(
                state: .paused(.visionUnsupported),
                pill: "Paused: Vision Unsupported",
                title: "Selected Model Has No Image Input (Visual Step Blocked)",
                controls: ["Select Model…", "Stop"],
                showsHeaderResume: false
            ),
            ExpectedBannerRow(
                state: .paused(.modelUnavailable(.modelNotReady)),
                pill: "Paused: Model Unavailable",
                title: "Apple Foundation Model Not Ready (modelNotReady)",
                controls: ["Re-check Readiness", "Select Model…"],
                showsHeaderResume: false
            ),
            ExpectedBannerRow(
                state: .paused(.modelUnavailable(.appleIntelligenceNotEnabled)),
                pill: "Paused: Model Unavailable",
                title: "Apple Intelligence Disabled (appleIntelligenceNotEnabled)",
                controls: ["Open System Settings", "Select Model…"],
                showsHeaderResume: false
            ),
            ExpectedBannerRow(
                state: .paused(.modelUnavailable(.deviceNotEligible)),
                pill: "Paused: Model Unavailable",
                title: "Mac Not Eligible for On-Device Model (deviceNotEligible)",
                controls: ["Select Model…"],
                showsHeaderResume: false
            ),
            ExpectedBannerRow(
                state: .paused(.modelUnavailable(.runtimeMissingOrInvalid)),
                pill: "Paused: Model Unavailable",
                title: "Selected Runtime Unavailable, Unsigned, or Uncontainable",
                controls: ["Re-check Readiness", "Select Model…"],
                showsHeaderResume: false
            ),
            ExpectedBannerRow(
                state: .paused(.authRequired),
                pill: "Paused: Sign-In Required",
                title: "Authentication Required or Expired",
                controls: ["Sign In / Update Key…", "Select Model…"],
                showsHeaderResume: false
            ),
            ExpectedBannerRow(
                state: .paused(.quotaOrRateLimited),
                pill: "Paused: Limit Reached",
                title: "Rate or Plan Quota Limit Reached (Mic & Task Paused)",
                controls: ["Resume", "Resume Task Only (Muted)", "Select Model…"],
                showsHeaderResume: true
            ),
            ExpectedBannerRow(
                state: .paused(.permissionRevoked(.accessibility)),
                pill: "Paused: Permission Needed",
                title: "Accessibility Access Required",
                controls: ["Open Privacy Settings", "Resume"],
                showsHeaderResume: true
            ),
            ExpectedBannerRow(
                state: .paused(.networkError),
                pill: "Paused: Network Error",
                title: "Connection Failed (No Fallback Performed)",
                controls: ["Resume", "Select Model…"],
                showsHeaderResume: true
            ),
            ExpectedBannerRow(
                state: .paused(.speechAssetMissing(localeIdentifier: "ja_JP")),
                pill: "Paused: Speech Pack Needed",
                title: "On-Device Speech Pack Required (ja_JP)",
                controls: ["Install Speech Pack", "Switch to Text (⌘D)"],
                showsHeaderResume: false
            ),
            ExpectedBannerRow(
                state: .paused(.targetAmbiguousOrStalled),
                pill: "Paused: Needs Guidance",
                title: "Target Ambiguous or Unchanged After Retry",
                controls: ["Resume", "Select Model…", "Stop"],
                showsHeaderResume: true
            )
        ]

        for row in pausedRows {
            let layout = SkydiveHUDLayoutDescriptor.resolve(
                sessionState: row.state,
                inputModality: .text,
                actionSpeedProfile: .balanced,
                provenanceBadge: .appleFoundationModelsDefault,
                isTurnInspectorPresented: false,
                hasActiveOverlays: false,
                quotaOrLimitNotice: "HTTP 429 Retry-After: 60s"
            )
            XCTAssertEqual(layout.hudPillLabel, row.pill)
            XCTAssertEqual(layout.showsHeaderResumeButton, row.showsHeaderResume)
            XCTAssertEqual(layout.bannerDescriptor?.title, row.title)
            XCTAssertEqual(layout.bannerDescriptor?.controlLabels, row.controls)

            if row.state == .paused(.quotaOrRateLimited) {
                XCTAssertEqual(layout.bannerDescriptor?.detailNotice, "HTTP 429 Retry-After: 60s")
            } else {
                XCTAssertNil(layout.bannerDescriptor?.detailNotice)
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

    @MainActor
    private func findSubview<T: NSView>(ofType targetType: T.Type, in root: NSView) -> T? {
        if let matched = root as? T {
            return matched
        }
        for child in root.subviews {
            if let found = findSubview(ofType: targetType, in: child) {
                return found
            }
        }
        return nil
    }

    @MainActor
    private func makeSolidTestPNGData(width: Int, height: Int) throws -> Data {
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        SkydiveTheme.dark.accentCyan.nsColor.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSGraphicsContext.restoreGraphicsState()

        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
