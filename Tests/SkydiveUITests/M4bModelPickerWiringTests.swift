import AppKit
import Foundation
import Observation
import SkydiveCore
@testable import SkydiveOrchestrator
@testable import SkydiveUI
import SwiftUI
import XCTest

@MainActor
@Observable
private final class MinimalM4bPickerCoordinator: SessionCoordinating {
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
    var supportedSpeechLocales: Set<String> = []
    var installedSpeechLocales: Set<String> = []
    var selectedSpeechLocale: String = "ja_JP"
    var hasAudioInputDevice: Bool = false
    var savedModelSelection: SavedModelSelection = .appleFoundationModels
    var endpointConfigurations: [EndpointConfiguration] = []
    var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]
    var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    var keychainPersistenceMode: KeychainPersistenceMode = .sessionEphemeralFallback(reason: "-34018")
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
    var microphoneAuthorizationState: MicrophoneAuthorizationState = .denied
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    var upsertedCalls: [(EndpointConfiguration, String?)] = []

    func submitUserText(_ text: String) {}
    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}
    func toggleInputModality() {}
    func setMicMuted(_ muted: Bool) {}
    func setActionSpeedProfile(_ profile: ActionSpeedProfile) {}
    func stopSession() {}
    func resumeSession() {}
    func resumeTaskOnlyMuted() {}
    func clearAnnotations() {}
    func handleInlineControl(_ control: InlineControlID) {}
    func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}
    func requestSpeechPackInstall(locale: String) {}
    func startWithTextOnly() {}
    func selectModel(_ selection: SavedModelSelection) { savedModelSelection = selection }
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {
        upsertedCalls.append((config, apiKey))
        if let idx = endpointConfigurations.firstIndex(where: { $0.id == config.id }) {
            endpointConfigurations[idx] = config
        } else {
            endpointConfigurations.append(config)
        }
    }
    func acknowledgeExternalRoute(for endpointID: UUID) {}
    func testConnectionAndCapabilities(for endpointID: UUID) {}
    func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) {}
    func setInitialInputModalityPreference(_ modality: InputModality) {}
    func setSelectedSpeechLocale(_ locale: String) {}
    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {}
    func setAppearanceMode(_ mode: AppearanceMode) {}
    func setHUDSnapCorner(_ corner: HUDSnapCorner) {}
    func clearTurnInspector() {}
    func setEvalJSONLLoggingEnabled(_ enabled: Bool) {}
    func requestMicrophonePermissionIfNotDetermined() async -> Bool { false }
}

@MainActor
final class M4bModelPickerWiringTests: XCTestCase {
    func testCreatorPresetSelectionResolvedOpenCodeProvenanceAndVertexDisclosureCard() {
        let coordinator = MinimalM4bPickerCoordinator()
        // First-launch passive rows remain strictly LM Studio, Ollama, MLX LM
        let initial = ModelPickerDescriptor.resolve(from: coordinator)
        XCTAssertEqual(initial.endpointRows.map(\.configuration.preset), [.lmStudio, .ollama, .mlxLM])

        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)

        // Drive creator preset switcher across all 5 presets (R1 P1-1 & P3-1)
        interaction.selectCreatorPreset(.openAICompatibleCustom)
        XCTAssertEqual(draftState.newCustomEndpointDraft.preset, .openAICompatibleCustom)
        draftState.newCustomEndpointDraft.baseURLString = "https://custom.example.test/v1"
        draftState.newCustomEndpointDraft.modelIdentifier = "custom-model"
        XCTAssertEqual(interaction.addCustomEndpointFromDraft()?.preset, .openAICompatibleCustom)

        interaction.selectCreatorPreset(.anthropicAPI)
        XCTAssertEqual(draftState.newCustomEndpointDraft.preset, .anthropicAPI)
        draftState.newCustomEndpointDraft.modelSpeedTier = .fastest
        let createdAnthropic = interaction.addCustomEndpointFromDraft()
        XCTAssertEqual(createdAnthropic?.preset, .anthropicAPI)
        XCTAssertEqual(createdAnthropic?.modelSpeedTier, .fastest)

        interaction.selectCreatorPreset(.geminiAPI)
        XCTAssertEqual(draftState.newCustomEndpointDraft.preset, .geminiAPI)
        XCTAssertNotNil(interaction.addCustomEndpointFromDraft())

        interaction.selectCreatorPreset(.geminiVertexADC)
        XCTAssertEqual(draftState.newCustomEndpointDraft.preset, .geminiVertexADC)
        draftState.newCustomEndpointDraft.vertexProjectID = "my-proj"
        draftState.newCustomEndpointDraft.vertexLocation = "us-central1"
        draftState.newCustomEndpointDraft.apiKeyInput = "ignored-key"
        let createdVertex = interaction.addCustomEndpointFromDraft()
        XCTAssertNotNil(createdVertex)
        XCTAssertNil(coordinator.upsertedCalls.last?.1)

        interaction.selectCreatorPreset(.openCodeCLI)
        XCTAssertEqual(draftState.newCustomEndpointDraft.preset, .openCodeCLI)
        draftState.newCustomEndpointDraft.openCodeProviderID = "openai"
        let createdOpenCode = interaction.addCustomEndpointFromDraft()
        XCTAssertNotNil(createdOpenCode)
        XCTAssertEqual(createdOpenCode?.modelIdentifier, "")

        interaction.selectCreatorPreset(.openCodeCLI)
        draftState.newCustomEndpointDraft.modelIdentifier = "gpt-4.1"
        draftState.newCustomEndpointDraft.openCodeProviderID = "openai"
        let createdOpenCodeB = interaction.addCustomEndpointFromDraft()
        XCTAssertNotNil(createdOpenCodeB)

        // Resolved OpenCode provenance and Vertex ADC disclosure propagate strictly to their own endpoint UUID (R2 P2-2 & P2-3)
        let vertexID = createdVertex!.id
        let openCodeID = createdOpenCode!.id
        let openCodeBID = createdOpenCodeB!.id
        var vertexB = createdVertex!; vertexB.id = UUID(); vertexB.displayName = "Vertex B"; vertexB.vertexProjectID = "proj-b"; vertexB.vertexLocation = "europe-west1"
        coordinator.upsertEndpointConfiguration(vertexB, apiKey: nil)
        let adcSummary = VertexADCStatusSummary(
            projectID: "my-proj", location: "us-central1", credentialType: "authorized_user",
            principalHint: "dev@example.com", resolvedScopes: ["https://www.googleapis.com/auth/cloud-platform"],
            billingProjectNotice: "GCP Billing (Quota: quota-1 / Resource: my-proj)", credentialSourceLabel: "~/.config/gcloud/application_default_credentials.json"
        )
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: vertexID)
        coordinator.provenanceBadge = ProvenanceBadge(
            brainLabel: "Vertex AI (my-proj/us-central1) (gemini-2.5-flash) -> us-central1-aiplatform.googleapis.com",
            payerLabel: "GCP Billing (Quota: quota-1 / Resource: my-proj)", transmittedModalities: [.systemPrompt], transmitsExternally: true,
            vertexADCDisclosure: adcSummary, sourceEndpointID: vertexID
        )
        coordinator.latestConnectionProbeResults[openCodeID] = ConnectionProbeResult(
            endpointID: openCodeID, reachable: true,
            resolvedProvenanceBadge: ProvenanceBadge(
                brainLabel: "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1",
                payerLabel: "OpenCode / Upstream Account (OpenAI)",
                transmittedModalities: [.systemPrompt], transmitsExternally: true, sourceEndpointID: openCodeID
            )
        )

        let resolved = ModelPickerDescriptor.resolve(from: coordinator)
        let byID = Dictionary(uniqueKeysWithValues: resolved.endpointRows.map { ($0.id, $0) })
        XCTAssertEqual(byID[vertexID]?.vertexADCDisclosure?.principalHint, "dev@example.com")
        XCTAssertEqual(byID[vertexID]?.vertexADCDisclosure?.resolvedScopes, ["https://www.googleapis.com/auth/cloud-platform"])
        XCTAssertEqual(byID[openCodeID]?.provenance.brainOrDestinationLabel, "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1")
        XCTAssertFalse(byID[vertexID]?.showsClearStoredKeyButton == true)
        XCTAssertFalse(byID[openCodeID]?.showsClearStoredKeyButton == true)

        // Same-preset switching isolation: Vertex A badge must never leak onto Vertex B (R2 P2-2)
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: vertexB.id)
        let switchedVertexRows = Dictionary(uniqueKeysWithValues: ModelPickerDescriptor.resolve(from: coordinator).endpointRows.map { ($0.id, $0) })
        XCTAssertNil(switchedVertexRows[vertexB.id]?.vertexADCDisclosure)
        XCTAssertFalse(switchedVertexRows[vertexB.id]?.provenance.brainOrDestinationLabel.contains("my-proj") == true)

        // Same-preset switching isolation: OpenCode A badge must never leak onto OpenCode B (R2 P2-2)
        coordinator.provenanceBadge = ProvenanceBadge(
            brainLabel: "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1",
            payerLabel: "OpenCode / Upstream Account (OpenAI)",
            transmittedModalities: [.systemPrompt], transmitsExternally: true, sourceEndpointID: openCodeID
        )
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: openCodeBID)
        let switchedOCRows = Dictionary(uniqueKeysWithValues: ModelPickerDescriptor.resolve(from: coordinator).endpointRows.map { ($0.id, $0) })
        XCTAssertTrue(switchedOCRows[openCodeBID]?.provenance.brainOrDestinationLabel.contains("Unverified") == true)

        // ProvenanceStripView exposes Vertex ADC disclosure (R2 P2-3)
        let stripFields = ProvenanceStripView.describe(ProvenanceBadge(
            brainLabel: "Vertex AI (my-proj/us-central1)", payerLabel: adcSummary.billingProjectNotice,
            transmittedModalities: [.systemPrompt], transmitsExternally: true,
            vertexADCDisclosure: adcSummary, sourceEndpointID: vertexID
        ))
        XCTAssertEqual(stripFields.orderedDisplayFields.count, 4)
        XCTAssertTrue(stripFields.vertexADCDisplayText?.contains("my-proj/us-central1") == true)
        XCTAssertTrue(stripFields.vertexADCDisplayText?.contains("dev@example.com") == true)
        XCTAssertTrue(stripFields.vertexADCDisplayText?.contains("cloud-platform") == true)
        XCTAssertTrue(stripFields.vertexADCDisplayText?.contains("quota-1") == true)
        let stripHost = NSHostingView(rootView: ProvenanceStripView(badge: ProvenanceBadge(
            brainLabel: "Vertex AI (my-proj/us-central1)", payerLabel: adcSummary.billingProjectNotice,
            transmittedModalities: [.systemPrompt], transmitsExternally: true,
            vertexADCDisclosure: adcSummary, sourceEndpointID: vertexID
        ), theme: .dark))
        stripHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(stripHost.fittingSize.width, 100)

        // Changing Vertex location resets externalRouteAcknowledged on save (R1 P2-2)
        var ackedVertex = createdVertex!; ackedVertex.externalRouteAcknowledged = true
        draftState.updateDraft(for: ackedVertex) { $0.vertexLocation = "global" }
        XCTAssertTrue(interaction.saveEditedEndpoint(for: ackedVertex))
        XCTAssertFalse(coordinator.upsertedCalls.last!.0.externalRouteAcknowledged)

        // Same-UUID edit mismatch: stale active badge/probe disclosure MUST NOT render after project/location change (R3 #7)
        var editedVertex = createdVertex!; editedVertex.vertexLocation = "europe-west1"
        coordinator.upsertEndpointConfiguration(editedVertex, apiKey: nil)
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: vertexID)
        coordinator.provenanceBadge = ProvenanceBadge(
            brainLabel: "Vertex AI (my-proj/us-central1) (gemini-2.5-flash) -> us-central1-aiplatform.googleapis.com",
            payerLabel: adcSummary.billingProjectNotice, transmittedModalities: [.systemPrompt], transmitsExternally: true,
            vertexADCDisclosure: adcSummary, sourceEndpointID: vertexID
        )
        coordinator.latestConnectionProbeResults[vertexID] = ConnectionProbeResult(
            endpointID: vertexID, reachable: true, resolvedProvenanceBadge: coordinator.provenanceBadge, vertexADCDisclosure: adcSummary
        )
        let editedRows = Dictionary(uniqueKeysWithValues: ModelPickerDescriptor.resolve(from: coordinator).endpointRows.map { ($0.id, $0) })
        XCTAssertNil(editedRows[vertexID]?.vertexADCDisclosure)
        XCTAssertNil(editedRows[vertexID]?.latestProbeResult, "Stale mismatched reachable Vertex probe must be cleared")
        XCTAssertTrue(editedRows[vertexID]?.provenance.brainOrDestinationLabel.contains("europe-west1-aiplatform.googleapis.com") == true)

        // R5 P2-4: Same-region different-project probe (with disclosure AND with nil disclosure + host-only brainLabel) MUST clear both disclosure and latestProbeResult
        coordinator.provenanceBadge = ProvenanceBadge(brainLabel: "Apple FM", payerLabel: "Local", transmittedModalities: [], transmitsExternally: false)
        var sameRegionVertex = createdVertex!; sameRegionVertex.vertexLocation = "us-central1"; sameRegionVertex.vertexProjectID = "my-proj"
        coordinator.upsertEndpointConfiguration(sameRegionVertex, apiKey: nil)
        let otherProjectADC = VertexADCStatusSummary(
            projectID: "other-proj", location: "us-central1", credentialType: "authorized_user",
            principalHint: "other@example.com", resolvedScopes: [], billingProjectNotice: "GCP Billing (other-proj)", credentialSourceLabel: "adc"
        )
        coordinator.latestConnectionProbeResults[vertexID] = ConnectionProbeResult(
            endpointID: vertexID, reachable: true,
            resolvedProvenanceBadge: ProvenanceBadge(
                brainLabel: "Vertex AI (other-proj/us-central1) (gemini-2.5-flash) -> us-central1-aiplatform.googleapis.com",
                payerLabel: "GCP Billing (other-proj)", transmittedModalities: [.systemPrompt], transmitsExternally: true,
                vertexADCDisclosure: otherProjectADC, sourceEndpointID: vertexID
            ),
            vertexADCDisclosure: otherProjectADC
        )
        let mismatchedProjRows = Dictionary(uniqueKeysWithValues: ModelPickerDescriptor.resolve(from: coordinator).endpointRows.map { ($0.id, $0) })
        XCTAssertNil(mismatchedProjRows[vertexID]?.vertexADCDisclosure)
        XCTAssertNil(mismatchedProjRows[vertexID]?.latestProbeResult)
        XCTAssertEqual(mismatchedProjRows[vertexID]?.provenance.brainOrDestinationLabel, "Vertex AI -> us-central1-aiplatform.googleapis.com")

        coordinator.latestConnectionProbeResults[vertexID] = ConnectionProbeResult(
            endpointID: vertexID, reachable: true,
            resolvedProvenanceBadge: ProvenanceBadge(
                brainLabel: "Vertex AI -> us-central1-aiplatform.googleapis.com",
                payerLabel: "GCP Billing", transmittedModalities: [.systemPrompt], transmitsExternally: true,
                vertexADCDisclosure: nil, sourceEndpointID: vertexID
            ),
            vertexADCDisclosure: nil
        )
        let hostOnlyRows = Dictionary(uniqueKeysWithValues: ModelPickerDescriptor.resolve(from: coordinator).endpointRows.map { ($0.id, $0) })
        XCTAssertNil(hostOnlyRows[vertexID]?.vertexADCDisclosure)
        XCTAssertNil(hostOnlyRows[vertexID]?.latestProbeResult)
        XCTAssertEqual(hostOnlyRows[vertexID]?.provenance.brainOrDestinationLabel, "Vertex AI -> us-central1-aiplatform.googleapis.com")

        // Render ModelPickerView with expanded creator drawer and Vertex disclosure card cleanly
        draftState.isNewCustomEndpointDrawerExpanded = true
        let host = NSHostingView(rootView: ModelPickerView(coordinator: coordinator, draftState: draftState, theme: .dark).frame(width: 680))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 100)
    }

    func testModelSwitchControllerMatchesNewBackendIDs() {
        let id = UUID()
        XCTAssertEqual(ModelSwitchController.selection(matching: .anthropicAPI(endpointID: id)), .configuredEndpoint(endpointID: id))
        XCTAssertEqual(ModelSwitchController.selection(matching: .geminiVertex(endpointID: id)), .configuredEndpoint(endpointID: id))
        XCTAssertEqual(ModelSwitchController.selection(matching: .openCode(endpointID: id)), .configuredEndpoint(endpointID: id))
    }
}
