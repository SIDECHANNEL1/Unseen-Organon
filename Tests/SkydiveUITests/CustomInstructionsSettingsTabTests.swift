import AppKit
import Foundation
import Observation
import SkydiveCore
import SkydiveUI
import SwiftUI
import XCTest

// MARK: - Isolated Recording SessionCoordinating Double (Zero Concrete SessionUIStore / Network / TCC)

@MainActor
@Observable
private final class RecordingCustomInstructionsCoordinator: SessionCoordinating {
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
    var installedSpeechLocales: Set<String> = []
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

    // M3 properties
    var microphoneAuthorizationStateOverride: MicrophoneAuthorizationState? = nil
    var microphoneAuthorizationState: MicrophoneAuthorizationState {
        microphoneAuthorizationStateOverride ?? ((permissionStatuses[.microphone] ?? false) ? .authorized : .denied)
    }
    var isMicMuted: Bool = false
    var isTTSSpeaking: Bool = false
    var lastAudioDiagnosticNotice: String? = nil
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    var activeSpeculativePreviewRing: SpeculativePreviewRing? = nil
    var customInstructionRules: [CustomInstructionRule] = []
    var customInstructionBudget: CustomInstructionBudgetSnapshot = .empty
    var customInstructionValidationMessage: String? = nil
    var planRevision: UInt64 = 0
    var stalePostCorrectionActionCount: Int = 0

    var requestedSpeechPackLocales: [String] = []
    var createAttempts: Int = 0
    var updateAttempts: Int = 0
    var deleteAttempts: [UUID] = []
    var reorderHistory: [[UUID]] = []
    var toggleHistory: [(id: UUID, isEnabled: Bool)] = []
    var dismissValidationCount: Int = 0

    func submitUserText(_ text: String) {}
    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}
    func toggleInputModality() { inputModality = inputModality.toggled }
    func setMicMuted(_ muted: Bool) {
        isMicMuted = muted
        sessionState = muted ? .muted : .listening
    }
    func setActionSpeedProfile(_ profile: ActionSpeedProfile) { actionSpeedProfile = profile }
    func stopSession() {
        isTTSSpeaking = false
        sessionState = .stopped
    }
    func resumeSession() { sessionState = .idle }
    func resumeTaskOnlyMuted() {
        isMicMuted = true
        sessionState = .muted
    }
    func clearAnnotations() { hasActiveOverlays = false }
    func handleInlineControl(_ control: InlineControlID) {}

    func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}
    func requestSpeechPackInstall(locale: String) {
        requestedSpeechPackLocales.append(locale)
    }
    func startWithTextOnly() {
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

    func createCustomInstruction(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String,
        isEnabled: Bool
    ) {
        createAttempts += 1
        let trimmed = instructionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            customInstructionValidationMessage = CustomInstructionValidationError.emptyInstructionText.localizedDescription
            return
        }
        if let secretCategory = detectFakeSecretCategory(in: trimmed) {
            customInstructionValidationMessage = CustomInstructionValidationError
                .prohibitedSecretLiteralDetected(category: secretCategory)
                .localizedDescription
            return
        }

        let candidate = CustomInstructionRule(
            scope: scope,
            appDisplayName: appDisplayName,
            instructionText: trimmed,
            isEnabled: isEnabled,
            sortOrder: customInstructionRules.count
        )
        var projected = customInstructionRules
        projected.append(candidate)
        let projectedBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: projected)
        if !projectedBudget.isWithinBudget {
            customInstructionValidationMessage = CustomInstructionValidationError.tokenBudgetExceeded(
                projectedTokens: projectedBudget.enabledTotalTokens,
                capTokens: projectedBudget.hardCapTokens
            ).localizedDescription
            return
        }

        customInstructionRules = projected
        customInstructionBudget = projectedBudget
        customInstructionValidationMessage = nil
    }

    func updateCustomInstruction(_ rule: CustomInstructionRule) {
        updateAttempts += 1
        guard let index = customInstructionRules.firstIndex(where: { $0.id == rule.id }) else {
            customInstructionValidationMessage = CustomInstructionValidationError.ruleNotFound(rule.id).localizedDescription
            return
        }
        let trimmed = rule.instructionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            customInstructionValidationMessage = CustomInstructionValidationError.emptyInstructionText.localizedDescription
            return
        }
        if let secretCategory = detectFakeSecretCategory(in: trimmed) {
            customInstructionValidationMessage = CustomInstructionValidationError
                .prohibitedSecretLiteralDetected(category: secretCategory)
                .localizedDescription
            return
        }

        var updated = rule
        updated.instructionText = trimmed
        var projected = customInstructionRules
        projected[index] = updated
        let projectedBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: projected)
        if !projectedBudget.isWithinBudget {
            customInstructionValidationMessage = CustomInstructionValidationError.tokenBudgetExceeded(
                projectedTokens: projectedBudget.enabledTotalTokens,
                capTokens: projectedBudget.hardCapTokens
            ).localizedDescription
            return
        }

        customInstructionRules = projected
        customInstructionBudget = projectedBudget
        customInstructionValidationMessage = nil
    }

    func deleteCustomInstruction(id: UUID) {
        deleteAttempts.append(id)
        customInstructionRules.removeAll { $0.id == id }
        normalizeSortOrders()
        customInstructionBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: customInstructionRules)
        customInstructionValidationMessage = nil
    }

    func reorderCustomInstructions(orderedIDs: [UUID]) {
        reorderHistory.append(orderedIDs)
        var byID: [UUID: CustomInstructionRule] = [:]
        for rule in customInstructionRules {
            byID[rule.id] = rule
        }
        var reordered: [CustomInstructionRule] = []
        for id in orderedIDs {
            if let matched = byID.removeValue(forKey: id) {
                reordered.append(matched)
            }
        }
        for remaining in customInstructionRules where byID[remaining.id] != nil {
            reordered.append(remaining)
        }
        customInstructionRules = reordered
        normalizeSortOrders()
        customInstructionBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: customInstructionRules)
    }

    func setCustomInstructionEnabled(id: UUID, isEnabled: Bool) {
        toggleHistory.append((id: id, isEnabled: isEnabled))
        guard let index = customInstructionRules.firstIndex(where: { $0.id == id }) else {
            return
        }
        var projected = customInstructionRules
        projected[index].isEnabled = isEnabled
        let projectedBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: projected)
        if !projectedBudget.isWithinBudget {
            customInstructionValidationMessage = CustomInstructionValidationError.tokenBudgetExceeded(
                projectedTokens: projectedBudget.enabledTotalTokens,
                capTokens: projectedBudget.hardCapTokens
            ).localizedDescription
            return
        }
        customInstructionRules = projected
        customInstructionBudget = projectedBudget
        customInstructionValidationMessage = nil
    }

    func dismissCustomInstructionValidationMessage() {
        dismissValidationCount += 1
        customInstructionValidationMessage = nil
    }

    private func normalizeSortOrders() {
        for idx in customInstructionRules.indices {
            customInstructionRules[idx].sortOrder = idx
        }
    }

    private func detectFakeSecretCategory(in text: String) -> String? {
        let skPrefix = ["sk", "-"].joined()
        if text.range(of: "(?:^|[^A-Za-z0-9])\(skPrefix)[A-Za-z0-9_-]{20,}", options: .regularExpression) != nil {
            return "api_key_sk"
        }
        return nil
    }
}

// MARK: - AX Snapshot Helper

@MainActor
private struct CustomInstructionsAXSnapshot {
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

final class CustomInstructionsSettingsTabTests: XCTestCase {
    @MainActor
    func testCreateInlineEditReorderToggleScopeAndDeleteFlowUpdatesLive200TokenMeter() throws {
        _ = NSApplication.shared

        let coordinator = RecordingCustomInstructionsCoordinator()
        let draftState = CustomInstructionsDraftState()
        let interaction = CustomInstructionsInteractionController(
            coordinator: coordinator,
            draftState: draftState,
            frontmostAppProvider: {
                (bundleIdentifier: "app.skydive.chart-fixture", displayName: "SkydiveChartFixture")
            }
        )

        // Initial state: empty list, 0 / 200 tokens, healthy cyan tone.
        var descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertEqual(descriptor.budgetMeterLabel, "0 / 200 tokens")
        XCTAssertEqual(descriptor.budgetMeterTone, .healthyCyan)
        XCTAssertEqual(
            CustomInstructionsSettingsTabDescriptor.precedenceDisclosureText,
            "Precedence: 1. Built-in safety & schema rules -> 2. Explicit per-turn user command (overrides saved defaults) -> 3. Enabled custom instructions."
        )
        XCTAssertEqual(descriptor.saveButtonLabel, "Add Rule")
        XCTAssertNil(descriptor.validationBannerMessage)

        // 1. Create Global (`All Apps`) rule.
        let globalText = "Default note app is SkydiveNoteFixtureA"
        draftState.instructionTextInput = globalText
        XCTAssertTrue(interaction.saveDraft())
        XCTAssertEqual(coordinator.customInstructionRules.count, 1)
        XCTAssertFalse(draftState.isEditingExistingRule)
        XCTAssertEqual(draftState.instructionTextInput, "")

        let globalRule = try XCTUnwrap(coordinator.customInstructionRules.first)
        XCTAssertEqual(globalRule.scope, .allApps)
        XCTAssertEqual(globalRule.instructionText, globalText)
        let globalCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(globalRule)

        // 2. Switch to `Per-App` scope and populate via `[ Use Frontmost App ]`.
        interaction.selectScope(.perApp)
        XCTAssertTrue(interaction.useFrontmostApp())
        XCTAssertEqual(draftState.bundleIdentifierInput, "app.skydive.chart-fixture")
        XCTAssertEqual(draftState.appDisplayNameInput, "SkydiveChartFixture")

        let perAppText = "Place chart legends on the top unless specified"
        draftState.instructionTextInput = perAppText
        XCTAssertTrue(interaction.saveDraft())
        XCTAssertEqual(coordinator.customInstructionRules.count, 2)

        let perAppRule = coordinator.customInstructionRules[1]
        XCTAssertEqual(perAppRule.scope, .perApp(bundleIdentifier: "app.skydive.chart-fixture"))
        let perAppCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(perAppRule)

        descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertEqual(descriptor.budgetMeterLabel, "\(globalCost + perAppCost) / 200 tokens")
        XCTAssertEqual(descriptor.budgetMeterTone, .healthyCyan)
        XCTAssertEqual(descriptor.rules[0].scopeBadgeLabel, "All Apps")
        XCTAssertEqual(descriptor.rules[1].scopeBadgeLabel, "Per-App (app.skydive.chart-fixture)")
        XCTAssertFalse(descriptor.rules[0].canMoveUp)
        XCTAssertTrue(descriptor.rules[0].canMoveDown)
        XCTAssertTrue(descriptor.rules[1].canMoveUp)
        XCTAssertFalse(descriptor.rules[1].canMoveDown)

        // 3. Inline edit + cancel preserves original; inline edit + save mutates in place.
        interaction.beginEditing(perAppRule)
        XCTAssertTrue(draftState.isEditingExistingRule)
        draftState.instructionTextInput = "Temporary cancelled edit"
        interaction.cancelEdit()
        XCTAssertFalse(draftState.isEditingExistingRule)
        XCTAssertEqual(coordinator.customInstructionRules[1].instructionText, perAppText)

        interaction.beginEditing(perAppRule)
        let editedText = "Place chart legends on the top by default"
        draftState.instructionTextInput = editedText
        XCTAssertTrue(interaction.saveDraft())
        XCTAssertEqual(coordinator.customInstructionRules[1].instructionText, editedText)
        let editedCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(coordinator.customInstructionRules[1])

        // 4. Reorder up swaps rule positions.
        interaction.moveRuleUp(id: perAppRule.id)
        XCTAssertEqual(coordinator.customInstructionRules.map(\.id), [perAppRule.id, globalRule.id])
        interaction.moveRuleDown(id: perAppRule.id)
        XCTAssertEqual(coordinator.customInstructionRules.map(\.id), [globalRule.id, perAppRule.id])

        // 5. Toggle enabled off reduces live meter immediately.
        interaction.setRuleEnabled(id: perAppRule.id, isEnabled: false)
        descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertEqual(descriptor.budgetMeterLabel, "\(globalCost) / 200 tokens")
        XCTAssertEqual(descriptor.budget.enabledRuleCount, 1)
        XCTAssertEqual(descriptor.budget.totalRuleCount, 2)

        interaction.setRuleEnabled(id: perAppRule.id, isEnabled: true)
        descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertEqual(descriptor.budgetMeterLabel, "\(globalCost + editedCost) / 200 tokens")

        // 6. Adding an enabled rule that brings total into 161...200 transitions meter to `.warningAmber`.
        var amberFiller = ""
        let unit = "Keep labels concise. "
        while true {
            let candidateRule = CustomInstructionRule(
                scope: .allApps,
                instructionText: amberFiller + unit
            )
            let cost = CustomInstructionTokenEstimator.estimateRuleCostTokens(candidateRule)
            let projectedTotal = globalCost + editedCost + cost
            if projectedTotal > 160 && projectedTotal <= 200 {
                amberFiller += unit
                break
            }
            if projectedTotal > 200 {
                XCTFail("Expected filler rule to land cleanly in 161..200 token amber band")
                break
            }
            amberFiller += unit
        }
        draftState.instructionTextInput = amberFiller
        XCTAssertTrue(interaction.saveDraft())
        descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertGreaterThan(descriptor.budget.enabledTotalTokens, 160)
        XCTAssertLessThanOrEqual(descriptor.budget.enabledTotalTokens, 200)
        XCTAssertEqual(descriptor.budgetMeterTone, .warningAmber)

        // 7. Mount Tab 4 in a non-modal NSWindow and verify live AX tree & zero blur views.
        let view = CustomInstructionsSettingsTabView(
            coordinator: coordinator,
            draftState: draftState,
            theme: .dark,
            frontmostAppProvider: {
                (bundleIdentifier: "app.skydive.chart-fixture", displayName: "SkydiveChartFixture")
            }
        )
        let hostWindow = makeTestHostWindow(rootView: view, size: NSSize(width: 780, height: 620))
        defer { hostWindow.close() }
        let contentView = try XCTUnwrap(hostWindow.contentView)
        flushLayout(contentView)
        XCTAssertFalse(containsBlurEffectView(in: contentView))
        XCTAssertNil(NSApp.modalWindow)

        let nodes = collectAXNodes(in: contentView)
        XCTAssertNotNil(nodes["settings.tabContent.customInstructions"])
        XCTAssertEqual(nodes["settings.customInstructions.budgetMeterLabel"]?.effectiveText, descriptor.budgetMeterLabel)
        XCTAssertNotNil(nodes["settings.customInstructions.row.\(globalRule.id.uuidString)"])
        XCTAssertNotNil(nodes["settings.customInstructions.toggle.\(globalRule.id.uuidString)"])
        XCTAssertNotNil(nodes["settings.customInstructions.scopeBadge.\(globalRule.id.uuidString)"])
        XCTAssertNotNil(nodes["settings.customInstructions.tokenBadge.\(globalRule.id.uuidString)"])
        XCTAssertNotNil(nodes["settings.customInstructions.moveUp.\(globalRule.id.uuidString)"])
        XCTAssertNotNil(nodes["settings.customInstructions.moveDown.\(globalRule.id.uuidString)"])
        XCTAssertNotNil(nodes["settings.customInstructions.edit.\(globalRule.id.uuidString)"])
        XCTAssertNotNil(nodes["settings.customInstructions.delete.\(globalRule.id.uuidString)"])

        // 8. Delete all rules returns meter to 0 / 200 tokens.
        for rule in coordinator.customInstructionRules {
            interaction.deleteRule(id: rule.id)
        }
        descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertEqual(descriptor.rules.count, 0)
        XCTAssertEqual(descriptor.budgetMeterLabel, "0 / 200 tokens")
        XCTAssertEqual(descriptor.budgetMeterTone, .healthyCyan)
    }

    @MainActor
    func testOverflowRuleDisplaysNonModalInlineBannerWithZeroNSAlertsAndExactAccessibilityIDs() throws {
        _ = NSApplication.shared

        let coordinator = RecordingCustomInstructionsCoordinator()
        let draftState = CustomInstructionsDraftState()
        let interaction = CustomInstructionsInteractionController(
            coordinator: coordinator,
            draftState: draftState,
            frontmostAppProvider: {
                (bundleIdentifier: "app.skydive.chart-fixture", displayName: "SkydiveChartFixture")
            }
        )

        // 1. Pinned 210-character Japanese CJK overflow fixture (`246` tokens > `200`).
        let cjkOverflow = String(repeating: "\u{3042}", count: 210)
        let cjkRule = CustomInstructionRule(scope: .allApps, instructionText: cjkOverflow)
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateRuleCostTokens(cjkRule), 246)

        draftState.instructionTextInput = cjkOverflow
        var descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertTrue(descriptor.draftExceedsBudget)
        XCTAssertEqual(descriptor.budgetMeterTone, .overflowPink)
        XCTAssertNotNil(descriptor.validationBannerMessage)

        XCTAssertFalse(interaction.saveDraft())
        XCTAssertTrue(coordinator.customInstructionRules.isEmpty)
        XCTAssertEqual(coordinator.createAttempts, 0)
        XCTAssertEqual(coordinator.updateAttempts, 0)
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertFalse(draftState.isDraftOverflowBannerDismissed)
        XCTAssertTrue(
            draftState.localValidationMessage?.contains("Custom instruction budget exceeded (246 / 200 tokens)") == true
        )
        descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertTrue(
            descriptor.validationBannerMessage?.contains("Custom instruction budget exceeded (246 / 200 tokens)") == true
        )

        // 2. Pinned 836-character ASCII overflow fixture (`228` tokens > `200`).
        let asciiOverflow = String(repeating: "Prefer concise ISO-8601 chart labels; ", count: 22)
        XCTAssertEqual(asciiOverflow.count, 836)
        let asciiRule = CustomInstructionRule(scope: .allApps, instructionText: asciiOverflow)
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateRuleCostTokens(asciiRule), 228)

        interaction.dismissValidationMessage()
        draftState.instructionTextInput = asciiOverflow
        XCTAssertFalse(interaction.saveDraft())
        XCTAssertTrue(coordinator.customInstructionRules.isEmpty)
        XCTAssertEqual(coordinator.createAttempts, 0)
        XCTAssertEqual(coordinator.updateAttempts, 0)
        XCTAssertFalse(draftState.isDraftOverflowBannerDismissed)
        XCTAssertTrue(
            draftState.localValidationMessage?.contains("Custom instruction budget exceeded (228 / 200 tokens)") == true
        )
        descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )
        XCTAssertTrue(
            descriptor.validationBannerMessage?.contains("Custom instruction budget exceeded (228 / 200 tokens)") == true
        )

        // 3. Mount Tab 4 and verify exact §3.7 accessibility identifiers, inline banner, dismiss button, and zero modals/blur.
        draftState.scopeKind = .perApp
        let tabView = CustomInstructionsSettingsTabView(
            coordinator: coordinator,
            draftState: draftState,
            theme: .dark,
            frontmostAppProvider: {
                (bundleIdentifier: "app.skydive.chart-fixture", displayName: "SkydiveChartFixture")
            }
        )
        let hostWindow = makeTestHostWindow(rootView: tabView, size: NSSize(width: 780, height: 620))
        defer { hostWindow.close() }
        let contentView = try XCTUnwrap(hostWindow.contentView)
        flushLayout(contentView)

        XCTAssertNil(NSApp.modalWindow)
        XCTAssertNil(hostWindow.attachedSheet)
        XCTAssertNil(hostWindow.sheetParent)
        XCTAssertFalse(containsBlurEffectView(in: contentView))

        let nodes = collectAXNodes(in: contentView)
        XCTAssertNotNil(nodes["settings.tabContent.customInstructions"])
        XCTAssertNotNil(nodes["settings.customInstructions.budgetMeterLabel"])
        XCTAssertNotNil(nodes["settings.customInstructions.precedenceDisclosure"])
        XCTAssertNotNil(nodes["settings.customInstructions.validationBanner"])
        XCTAssertNotNil(nodes["settings.customInstructions.validationDismissButton"])
        XCTAssertNotNil(nodes["settings.customInstructions.scopePicker.allApps"])
        XCTAssertNotNil(nodes["settings.customInstructions.scopePicker.perApp"])
        XCTAssertNotNil(nodes["settings.customInstructions.bundleIDField"])
        XCTAssertNotNil(nodes["settings.customInstructions.useFrontmostAppButton"])
        XCTAssertNotNil(nodes["settings.customInstructions.instructionTextField"])
        XCTAssertNotNil(nodes["settings.customInstructions.draftTokenCountLabel"])
        XCTAssertNotNil(nodes["settings.customInstructions.saveRuleButton"])

        // Dismiss button clears inline validation banner cleanly.
        let dismissNode = try XCTUnwrap(nodes["settings.customInstructions.validationDismissButton"])
        XCTAssertTrue(dismissNode.element.accessibilityPerformPress())
        XCTAssertGreaterThanOrEqual(coordinator.dismissValidationCount, 1)
        XCTAssertNil(coordinator.customInstructionValidationMessage)

        // 4. Secret-literal rejection surfaces static category inline without echoing secret characters.
        let fakeSecret = ["sk-", String(repeating: "A", count: 24)].joined()
        draftState.scopeKind = .allApps
        draftState.instructionTextInput = "Use token \(fakeSecret)"
        XCTAssertTrue(interaction.saveDraft()) // Token count within budget; coordinator store rejects secret.
        XCTAssertTrue(coordinator.customInstructionRules.isEmpty)
        let secretError = try XCTUnwrap(coordinator.customInstructionValidationMessage)
        XCTAssertTrue(secretError.contains("api_key_sk"))
        XCTAssertFalse(secretError.contains(fakeSecret))
    }

    @MainActor
    func testRejectedOverBudgetDraftNeverEnqueuesCoordinatorMutationOrSavesAfterBudgetFreed() throws {
        let coordinator = RecordingCustomInstructionsCoordinator()
        let draftState = CustomInstructionsDraftState()
        let interaction = CustomInstructionsInteractionController(
            coordinator: coordinator,
            draftState: draftState,
            frontmostAppProvider: {
                (bundleIdentifier: "app.skydive.chart-fixture", displayName: "SkydiveChartFixture")
            }
        )

        // Save an initial enabled rule (~120 tokens).
        draftState.scopeKind = .allApps
        draftState.instructionTextInput = String(repeating: "a", count: 440)
        let firstCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(
            CustomInstructionRule(scope: .allApps, instructionText: draftState.instructionTextInput)
        )
        XCTAssertGreaterThan(firstCost, 100)
        XCTAssertLessThan(firstCost, 200)
        XCTAssertTrue(interaction.saveDraft())
        XCTAssertEqual(coordinator.createAttempts, 1)
        XCTAssertEqual(coordinator.updateAttempts, 0)
        XCTAssertEqual(coordinator.customInstructionRules.count, 1)
        let existingRule = try XCTUnwrap(coordinator.customInstructionRules.first)

        // Attempt to create a second draft that pushes projected tokens past 200: must not enqueue create.
        draftState.scopeKind = .allApps
        draftState.instructionTextInput = String(repeating: "b", count: 400)
        XCTAssertFalse(interaction.saveDraft())
        XCTAssertEqual(coordinator.createAttempts, 1)
        XCTAssertEqual(coordinator.updateAttempts, 0)
        XCTAssertEqual(coordinator.customInstructionRules.count, 1)
        XCTAssertFalse(draftState.isDraftOverflowBannerDismissed)
        XCTAssertTrue(
            draftState.localValidationMessage?.contains("Custom instruction budget exceeded (") == true
        )

        // Attempt to edit the existing rule to an over-budget payload: must not enqueue update.
        interaction.beginEditing(existingRule)
        draftState.instructionTextInput = String(repeating: "c", count: 900)
        XCTAssertFalse(interaction.saveDraft())
        XCTAssertEqual(coordinator.createAttempts, 1)
        XCTAssertEqual(coordinator.updateAttempts, 0)
        XCTAssertEqual(coordinator.customInstructionRules.first?.instructionText, existingRule.instructionText)

        // Disabling and deleting the existing rule frees budget, and no rejected draft was ever enqueued/saved.
        interaction.setRuleEnabled(id: existingRule.id, isEnabled: false)
        interaction.deleteRule(id: existingRule.id)
        XCTAssertTrue(coordinator.customInstructionRules.isEmpty)
        XCTAssertEqual(coordinator.createAttempts, 1)
        XCTAssertEqual(coordinator.updateAttempts, 0)
    }

    @MainActor
    func testOnboardingAndPermissionsTabDisplay1ClickInstallByteProgressAndHUDDistinguishesVolatileVsFinalVoiceInk() throws {
        _ = NSApplication.shared

        let coordinator = RecordingCustomInstructionsCoordinator()
        coordinator.inputModality = .voice
        coordinator.sessionState = .listening
        coordinator.supportedSpeechLocales = ["ja_JP", "en_US"]
        coordinator.installedSpeechLocales = []
        coordinator.selectedSpeechLocale = "ja_JP"

        // 1. Downloading byte progress (`14.2 MB / 48.0 MB — 30%`) disables duplicate install clicks in both Onboarding and Settings Tab 1.
        let downloading = SpeechLocaleInstallProgress(
            localeIdentifier: "ja_JP",
            phase: .downloading,
            completedBytes: 14_200_000,
            totalBytes: 48_000_000,
            fractionCompleted: 0.30
        )
        coordinator.speechPackInstallProgressByLocale["ja_JP"] = downloading
        XCTAssertEqual(downloading.formattedStatusLabel, "Downloading (14.2 MB / 48.0 MB — 30%)")

        let onboardingDescriptor = SystemReadinessChecklistDescriptor.resolve(from: coordinator)
        let onboardingVoiceItem = try XCTUnwrap(onboardingDescriptor.item(.voiceAndSpeechPacks))
        let onboardingJa = try XCTUnwrap(onboardingVoiceItem.speechLocaleStatuses.first { $0.localeIdentifier == "ja_JP" })
        XCTAssertTrue(onboardingJa.isInstalling)
        XCTAssertFalse(onboardingJa.canInstall)
        XCTAssertEqual(onboardingJa.installProgressLabel, "Downloading (14.2 MB / 48.0 MB — 30%)")
        XCTAssertTrue(onboardingVoiceItem.isSelectedSpeechPackInstalling)
        XCTAssertTrue(onboardingDescriptor.isStartWithTextOnlyEnabled)

        let permissionsDescriptor = PermissionsSettingsTabDescriptor.resolve(from: coordinator)
        let permissionsJa = try XCTUnwrap(permissionsDescriptor.speechLocaleRows.first { $0.localeIdentifier == "ja_JP" })
        XCTAssertTrue(permissionsJa.isInstalling)
        XCTAssertFalse(permissionsJa.isInstallButtonEnabled)
        XCTAssertEqual(permissionsJa.installProgressLabel, "Downloading (14.2 MB / 48.0 MB — 30%)")

        // 2. Failed install shows inline error detail and re-enables 1-click `[ Install Speech Pack ]` retry.
        coordinator.speechPackInstallProgressByLocale["ja_JP"] = SpeechLocaleInstallProgress(
            localeIdentifier: "ja_JP",
            phase: .failed,
            errorDescription: "Offline"
        )
        let failedOnboarding = SystemReadinessChecklistDescriptor.resolve(from: coordinator)
        let failedJaOnboarding = try XCTUnwrap(
            failedOnboarding.item(.voiceAndSpeechPacks)?.speechLocaleStatuses.first { $0.localeIdentifier == "ja_JP" }
        )
        XCTAssertFalse(failedJaOnboarding.isInstalling)
        XCTAssertTrue(failedJaOnboarding.canInstall)
        XCTAssertEqual(failedJaOnboarding.installProgressLabel, "Install Failed (Offline)")

        let failedPermissions = PermissionsSettingsTabDescriptor.resolve(from: coordinator)
        let failedJaPermissions = try XCTUnwrap(failedPermissions.speechLocaleRows.first { $0.localeIdentifier == "ja_JP" })
        XCTAssertFalse(failedJaPermissions.isInstalling)
        XCTAssertTrue(failedJaPermissions.isInstallButtonEnabled)
        XCTAssertEqual(failedJaPermissions.installProgressLabel, "Install Failed (Offline)")
        XCTAssertEqual(failedJaPermissions.installErrorDetail, "Offline")

        // 3. HUD volatile vs final voice ink styling + static `"Speaking"` badge + diagnostic caption.
        let volatileEntry = TranscriptEntry(role: .user, text: "テストメモを開いて", isFinal: false, modality: .voice)
        let finalEntry = TranscriptEntry(role: .user, text: "テストメモを開いて、タイトルを完了に変えて", isFinal: true, modality: .voice)

        let darkVolatileStyle = SkydiveHUDView.transcriptRowStyle(for: volatileEntry, theme: .dark)
        let darkFinalStyle = SkydiveHUDView.transcriptRowStyle(for: finalEntry, theme: .dark)
        XCTAssertEqual(darkVolatileStyle.inkToken, SkydiveTheme.dark.inkSecondary)
        XCTAssertEqual(darkVolatileStyle.inkToken.hex, "#9ab0c4")
        XCTAssertEqual(darkVolatileStyle.accessibilityIdentifier, "hud.transcript.volatileUserRow")
        XCTAssertTrue(darkVolatileStyle.isVolatileUserSpeech)
        XCTAssertEqual(darkFinalStyle.inkToken, SkydiveTheme.dark.inkPrimary)
        XCTAssertEqual(darkFinalStyle.inkToken.hex, "#eaf7ff")
        XCTAssertEqual(darkFinalStyle.accessibilityIdentifier, "hud.transcript.finalUserRow")
        XCTAssertFalse(darkFinalStyle.isVolatileUserSpeech)

        let lightVolatileStyle = SkydiveHUDView.transcriptRowStyle(for: volatileEntry, theme: .light)
        let lightFinalStyle = SkydiveHUDView.transcriptRowStyle(for: finalEntry, theme: .light)
        XCTAssertEqual(lightVolatileStyle.inkToken.hex, "#3e5469")
        XCTAssertEqual(lightFinalStyle.inkToken.hex, "#0d1824")

        coordinator.transcriptEntries = [volatileEntry, finalEntry]
        coordinator.isTTSSpeaking = true
        coordinator.lastAudioDiagnosticNotice = "Local voice Kyoko unavailable; using system fallback."

        let hudLayout = SkydiveHUDLayoutDescriptor.resolve(from: coordinator)
        XCTAssertEqual(hudLayout.hudPillLabel, "Listening")
        XCTAssertTrue(hudLayout.isTTSSpeaking)
        XCTAssertEqual(hudLayout.speakingBadgeLabel, "Speaking")
        XCTAssertEqual(hudLayout.audioDiagnosticNotice, "Local voice Kyoko unavailable; using system fallback.")

        let hudView = SkydiveHUDView(coordinator: coordinator)
        let hudWindow = makeTestHostWindow(rootView: hudView, size: NSSize(width: 780, height: 280))
        defer { hudWindow.close() }
        let hudContent = try XCTUnwrap(hudWindow.contentView)
        flushLayout(hudContent)

        let hudNodes = collectAXNodes(in: hudContent)
        XCTAssertNotNil(hudNodes["hud.root"])
        XCTAssertNotNil(hudNodes["hud.header.statePill"])
        XCTAssertEqual(hudNodes["hud.header.speakingBadge"]?.effectiveText, "Speaking")
        XCTAssertEqual(
            hudNodes["hud.audio.diagnosticNotice"]?.effectiveText,
            "Local voice Kyoko unavailable; using system fallback."
        )
        XCTAssertNotNil(hudNodes["hud.transcript.volatileUserRow"])
        XCTAssertNotNil(hudNodes["hud.transcript.finalUserRow"])
        XCTAssertNotNil(hudNodes["hud.input.modalityToggle"])
        XCTAssertNotNil(hudNodes["hud.input.micMuteButton"])

        // Clearing `isTTSSpeaking` and diagnostic notice removes both rows immediately.
        coordinator.isTTSSpeaking = false
        coordinator.lastAudioDiagnosticNotice = nil
        let clearedLayout = SkydiveHUDLayoutDescriptor.resolve(from: coordinator)
        XCTAssertNil(clearedLayout.speakingBadgeLabel)
        XCTAssertNil(clearedLayout.audioDiagnosticNotice)
    }

    // MARK: - Helpers

    @MainActor
    private func makeTestHostWindow<V: View>(rootView: V, size: NSSize) -> NSWindow {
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
    private func flushLayout(_ rootContent: NSView) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        rootContent.needsLayout = true
        rootContent.layoutSubtreeIfNeeded()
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
    private func collectAXNodes(in root: Any) -> [String: CustomInstructionsAXSnapshot] {
        var table: [String: CustomInstructionsAXSnapshot] = [:]
        var visited: Set<ObjectIdentifier> = []
        visitAXNode(root, visited: &visited, into: &table)
        return table
    }

    @MainActor
    private func visitAXNode(
        _ raw: Any,
        visited: inout Set<ObjectIdentifier>,
        into table: inout [String: CustomInstructionsAXSnapshot]
    ) {
        let objectID = ObjectIdentifier(raw as AnyObject)
        guard visited.insert(objectID).inserted else {
            return
        }

        if let element = raw as? (any NSAccessibilityProtocol) {
            if let identifier = element.accessibilityIdentifier(), !identifier.isEmpty {
                let role = element.accessibilityRole()
                let snapshot = CustomInstructionsAXSnapshot(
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
}
