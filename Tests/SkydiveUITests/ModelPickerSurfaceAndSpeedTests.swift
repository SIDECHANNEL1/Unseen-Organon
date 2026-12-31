import AppKit
import Foundation
import Observation
import SkydiveCore
import SkydiveOrchestrator
import SkydiveUI
import SwiftUI
import XCTest

@MainActor
@Observable
private final class SurfaceTestSessionCoordinator: SessionCoordinating {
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
    var installedSpeechLocales: Set<String> = ["ja_JP"]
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
    var microphoneAuthorizationState: MicrophoneAuthorizationState = .authorized
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]

    var upsertCalls: [(config: EndpointConfiguration, apiKey: String?)] = []
    var selectedModelHistory: [SavedModelSelection] = []

    func submitUserText(_ text: String) {}
    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}
    func toggleInputModality() {}
    func setMicMuted(_ muted: Bool) {}
    func setActionSpeedProfile(_ profile: ActionSpeedProfile) { actionSpeedProfile = profile }
    func stopSession() { sessionState = .stopped }
    func resumeSession() { sessionState = .idle }
    func resumeTaskOnlyMuted() { sessionState = .muted }
    func clearAnnotations() { hasActiveOverlays = false }
    func handleInlineControl(_ control: InlineControlID) {}
    func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}
    func requestSpeechPackInstall(locale: String) {}
    func startWithTextOnly() {}
    func selectModel(_ selection: SavedModelSelection) {
        savedModelSelection = selection
        selectedModelHistory.append(selection)
    }
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {
        upsertCalls.append((config: config, apiKey: apiKey))
        if let index = endpointConfigurations.firstIndex(where: { $0.id == config.id }) {
            endpointConfigurations[index] = config
        } else {
            endpointConfigurations.append(config)
        }
    }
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
    func requestMicrophonePermissionIfNotDetermined() async -> Bool { false }
}

private actor SpySpeedTierBackendBuilder: ModelBackendBuilding {
    private(set) var lastBuiltEndpoints: [EndpointConfiguration] = []
    private(set) var lastBuiltSelection: SavedModelSelection?

    func makeBackend(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> any ModelBackend {
        lastBuiltSelection = selection
        lastBuiltEndpoints = endpoints
        return FailClosedUnavailableModelBackend(
            selection: selection,
            endpoint: selection.configuredEndpointID.flatMap { id in
                endpoints.first(where: { $0.id == id })
            },
            failure: ProviderError.authRequired
        )
    }

    func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
        .systemDataProtectionKeychain
    }

    func clearAPIKey(for originURL: URL) async throws {}

    func currentKeychainMode() async -> KeychainPersistenceMode {
        .systemDataProtectionKeychain
    }
}

private extension SavedModelSelection {
    var configuredEndpointID: UUID? {
        if case .configuredEndpoint(let endpointID) = self {
            return endpointID
        }
        return nil
    }
}

final class ModelPickerSurfaceAndSpeedTests: XCTestCase {
    @MainActor
    func testAppleFMAvailabilityLabelsAcrossPausedStatesWithZeroFallback() {
        let coordinator = SurfaceTestSessionCoordinator()
        coordinator.savedModelSelection = .appleFoundationModels

        let unavailableCases: [(SessionState, String, String)] = [
            (
                .paused(.modelUnavailable(.modelNotReady)),
                "Paused: Model Unavailable",
                "Apple Foundation Model Not Ready (modelNotReady)"
            ),
            (
                .paused(.modelUnavailable(.appleIntelligenceNotEnabled)),
                "Paused: Model Unavailable",
                "Apple Intelligence Disabled (appleIntelligenceNotEnabled)"
            ),
            (
                .paused(.modelUnavailable(.deviceNotEligible)),
                "Paused: Model Unavailable",
                "Mac Not Eligible for On-Device Model (deviceNotEligible)"
            ),
            (
                .paused(.modelUnavailable(.runtimeMissingOrInvalid)),
                "Paused: Model Unavailable",
                "Selected Runtime Unavailable, Unsigned, or Uncontainable"
            ),
            (
                .paused(.authRequired),
                "Paused: Sign-In Required",
                "Authentication Required or Expired"
            ),
            (
                .paused(.quotaOrRateLimited),
                "Paused: Limit Reached",
                "Rate or Plan Quota Limit Reached (Mic & Task Paused)"
            ),
            (
                .paused(.networkError),
                "Paused: Network Error",
                "Connection Failed (No Fallback Performed)"
            )
        ]

        for (state, expectedPill, expectedDetail) in unavailableCases {
            coordinator.sessionState = state
            let descriptor = ModelPickerDescriptor.resolve(from: coordinator)
            XCTAssertEqual(descriptor.appleFMRow.availability.badgeLabel, expectedPill)
            XCTAssertEqual(descriptor.appleFMRow.availability.detailMessage, expectedDetail)
            XCTAssertEqual(descriptor.appleFMRow.availability.tone, .unavailable)
            XCTAssertTrue(descriptor.appleFMRow.availability.showsNoFallbackNote)
            XCTAssertEqual(coordinator.savedModelSelection, .appleFoundationModels)
        }

        coordinator.sessionState = .paused(.modelChanged)
        let changedDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        XCTAssertEqual(changedDescriptor.appleFMRow.availability.badgeLabel, "Paused: Model Changed")
        XCTAssertEqual(changedDescriptor.appleFMRow.availability.tone, .caution)
        XCTAssertFalse(changedDescriptor.appleFMRow.availability.showsNoFallbackNote)

        coordinator.sessionState = .idle
        let activeDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        XCTAssertEqual(activeDescriptor.appleFMRow.availability.badgeLabel, "Active")
        XCTAssertEqual(activeDescriptor.appleFMRow.availability.tone, .ready)

        // When another endpoint is selected, Apple FM row reports calm neutral On-Device badge.
        let lmStudio = EndpointConfiguration(
            displayName: "LM Studio",
            preset: .lmStudio,
            baseURLString: "http://127.0.0.1:1234/v1",
            modelIdentifier: "local-vlm"
        )
        coordinator.endpointConfigurations = [lmStudio]
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: lmStudio.id)
        let unselectedDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        XCTAssertEqual(unselectedDescriptor.appleFMRow.availability.badgeLabel, "On-Device")
        XCTAssertEqual(unselectedDescriptor.appleFMRow.availability.tone, .neutral)
    }

    @MainActor
    func testEndpointRowAvailabilityReflectsProbeSetupAckAndSelectedPausedStates() throws {
        let coordinator = SurfaceTestSessionCoordinator()

        let reachableEndpoint = EndpointConfiguration(
            displayName: "Anthropic Prod",
            preset: .anthropicAPI,
            baseURLString: "https://api.anthropic.com",
            modelIdentifier: "claude-sonnet-4-6"
        )
        let failedProbeEndpoint = EndpointConfiguration(
            displayName: "Gemini Key",
            preset: .geminiAPI,
            baseURLString: "https://generativelanguage.googleapis.com",
            modelIdentifier: "gemini-2.5-flash"
        )
        let incompleteVertexEndpoint = EndpointConfiguration(
            displayName: "Vertex Incomplete",
            preset: .geminiVertexADC,
            baseURLString: "",
            modelIdentifier: "gemini-2.5-flash",
            vertexProjectID: "",
            vertexLocation: ""
        )
        let emptyModelEndpoint = EndpointConfiguration(
            displayName: "Custom Empty Model",
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.test/v1",
            modelIdentifier: ""
        )
        let unprobedEndpoint = EndpointConfiguration(
            displayName: "LM Studio Local",
            preset: .lmStudio,
            baseURLString: "http://127.0.0.1:1234/v1",
            modelIdentifier: "qwen2.5-vl"
        )

        coordinator.endpointConfigurations = [
            reachableEndpoint,
            failedProbeEndpoint,
            incompleteVertexEndpoint,
            emptyModelEndpoint,
            unprobedEndpoint
        ]
        coordinator.latestConnectionProbeResults[reachableEndpoint.id] = ConnectionProbeResult(
            endpointID: reachableEndpoint.id,
            reachable: true,
            httpStatusCode: 200,
            detectedAcceptsStillImages: true,
            detectedStructuredOutput: .toolCallJSON,
            latencyMs: 38
        )
        coordinator.latestConnectionProbeResults[failedProbeEndpoint.id] = ConnectionProbeResult(
            endpointID: failedProbeEndpoint.id,
            reachable: false,
            httpStatusCode: 401,
            errorDescription: "Authentication rejected (HTTP 401/403) by Gemini Key."
        )

        let descriptor = ModelPickerDescriptor.resolve(from: coordinator)

        let reachableRow = try XCTUnwrap(descriptor.endpointRows.first { $0.id == reachableEndpoint.id })
        XCTAssertEqual(reachableRow.availability.badgeLabel, "Available")
        XCTAssertEqual(reachableRow.availability.tone, .ready)

        let failedRow = try XCTUnwrap(descriptor.endpointRows.first { $0.id == failedProbeEndpoint.id })
        XCTAssertEqual(failedRow.availability.badgeLabel, "Unavailable")
        XCTAssertEqual(failedRow.availability.tone, .unavailable)
        XCTAssertTrue(failedRow.availability.showsNoFallbackNote)
        XCTAssertEqual(failedRow.availability.detailMessage, "Authentication rejected (HTTP 401/403) by Gemini Key.")

        let vertexRow = try XCTUnwrap(descriptor.endpointRows.first { $0.id == incompleteVertexEndpoint.id })
        XCTAssertEqual(vertexRow.availability.badgeLabel, "Setup Required")
        XCTAssertEqual(vertexRow.availability.tone, .caution)
        XCTAssertTrue(vertexRow.availability.detailMessage?.contains("Project ID") == true)

        let emptyModelRow = try XCTUnwrap(descriptor.endpointRows.first { $0.id == emptyModelEndpoint.id })
        XCTAssertEqual(emptyModelRow.availability.badgeLabel, "Setup Required")
        XCTAssertEqual(emptyModelRow.availability.tone, .caution)

        let unprobedRow = try XCTUnwrap(descriptor.endpointRows.first { $0.id == unprobedEndpoint.id })
        XCTAssertEqual(unprobedRow.availability.badgeLabel, "Not Checked")
        XCTAssertEqual(unprobedRow.availability.tone, .neutral)

        // Passive unacknowledged Ollama row reports Ack Required.
        let passiveOllama = try XCTUnwrap(descriptor.endpointRows.first { $0.configuration.preset == .ollama })
        XCTAssertEqual(passiveOllama.availability.badgeLabel, "Ack Required")
        XCTAssertEqual(passiveOllama.availability.tone, .caution)

        // Selected endpoint reflects live sessionState blocking paused labels.
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: reachableEndpoint.id)
        let pausedEndpointCases: [(SessionState, String, String)] = [
            (.paused(.visionUnsupported), "Paused: Vision Unsupported", "Selected Model Has No Image Input (Visual Step Blocked)"),
            (.paused(.authRequired), "Paused: Sign-In Required", "Authentication Required or Expired"),
            (.paused(.quotaOrRateLimited), "Paused: Limit Reached", "Rate or Plan Quota Limit Reached (Mic & Task Paused)"),
            (.paused(.networkError), "Paused: Network Error", "Connection Failed (No Fallback Performed)")
        ]
        for (state, expectedPill, expectedDetail) in pausedEndpointCases {
            coordinator.sessionState = state
            let liveDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
            let liveRow = try XCTUnwrap(liveDescriptor.endpointRows.first { $0.id == reachableEndpoint.id })
            XCTAssertEqual(liveRow.availability.badgeLabel, expectedPill)
            XCTAssertEqual(liveRow.availability.detailMessage, expectedDetail)
            XCTAssertEqual(liveRow.availability.tone, .unavailable)
            XCTAssertTrue(liveRow.availability.showsNoFallbackNote)
        }
    }

    @MainActor
    func testVertexADCMismatchedProbeDoesNotReportStaleAvailability() throws {
        let coordinator = SurfaceTestSessionCoordinator()
        let vertex = EndpointConfiguration(
            displayName: "Vertex Current",
            preset: .geminiVertexADC,
            baseURLString: "",
            modelIdentifier: "gemini-2.5-flash",
            vertexProjectID: "proj-new",
            vertexLocation: "us-central1"
        )
        coordinator.endpointConfigurations = [vertex]
        coordinator.latestConnectionProbeResults[vertex.id] = ConnectionProbeResult(
            endpointID: vertex.id,
            reachable: true,
            httpStatusCode: 200,
            vertexADCDisclosure: VertexADCStatusSummary(
                projectID: "proj-old",
                location: "us-east4",
                credentialType: "authorized_user",
                billingProjectNotice: "GCP Billing (proj-old)",
                credentialSourceLabel: "ADC"
            )
        )

        let descriptor = ModelPickerDescriptor.resolve(from: coordinator)
        let row = try XCTUnwrap(descriptor.endpointRows.first { $0.id == vertex.id })
        XCTAssertNil(row.latestProbeResult)
        XCTAssertEqual(row.availability.badgeLabel, "Not Checked")
        XCTAssertEqual(row.availability.tone, .neutral)
    }

    @MainActor
    func testModelSpeedSelectorSupportedPresetsPersistAndSyncDraftState() throws {
        let coordinator = SurfaceTestSessionCoordinator()
        let anthropic = EndpointConfiguration(
            displayName: "Anthropic API",
            preset: .anthropicAPI,
            baseURLString: "https://api.anthropic.com",
            modelIdentifier: "claude-sonnet-4-6",
            modelSpeedTier: .standard
        )
        let gemini = EndpointConfiguration(
            displayName: "Gemini API",
            preset: .geminiAPI,
            baseURLString: "https://generativelanguage.googleapis.com",
            modelIdentifier: "gemini-2.5-flash",
            modelSpeedTier: .standard
        )
        let vertex = EndpointConfiguration(
            displayName: "Vertex AI",
            preset: .geminiVertexADC,
            baseURLString: "",
            modelIdentifier: "gemini-2.5-flash",
            modelSpeedTier: .standard,
            vertexProjectID: "my-gcp-project",
            vertexLocation: "us-central1"
        )
        coordinator.endpointConfigurations = [anthropic, gemini, vertex]
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: anthropic.id)

        let draftState = ModelPickerDraftState()
        draftState.endpointDrafts[anthropic.id] = ModelPickerDraftState.EndpointFormDraft(from: anthropic)
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)

        let descriptor = ModelPickerDescriptor.resolve(from: coordinator)
        let speedDescriptor = ModelSpeedSelectorDescriptor.resolve(from: descriptor)
        XCTAssertTrue(speedDescriptor.isSupported)
        XCTAssertEqual(speedDescriptor.availableTiers, [.standard, .fastest])
        XCTAssertEqual(speedDescriptor.selectedTier, .standard)
        XCTAssertEqual(speedDescriptor.currentSelectionLabel, "Standard")
        XCTAssertTrue(speedDescriptor.capabilityNote.contains("1,024-token cap"))

        // Selecting already-active tier is a calm no-op (no unnecessary upsert).
        XCTAssertTrue(interaction.setActiveModelSpeedTier(.standard, using: descriptor))
        XCTAssertTrue(coordinator.upsertCalls.isEmpty)

        // Switching to Fastest persists with apiKey == nil and keeps open editor draft in sync.
        XCTAssertTrue(interaction.setActiveModelSpeedTier(.fastest, using: descriptor))
        XCTAssertEqual(coordinator.upsertCalls.count, 1)
        XCTAssertEqual(coordinator.upsertCalls.last?.config.modelSpeedTier, .fastest)
        XCTAssertNil(coordinator.upsertCalls.last?.apiKey)
        XCTAssertEqual(draftState.endpointDrafts[anthropic.id]?.modelSpeedTier, .fastest)
        XCTAssertEqual(draftState.inlineStatusNotice, "Saving Anthropic API Model Speed: Fastest\u{2026}")

        let updatedDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        let updatedSpeed = ModelSpeedSelectorDescriptor.resolve(from: updatedDescriptor)
        XCTAssertEqual(updatedSpeed.selectedTier, .fastest)
        XCTAssertEqual(updatedSpeed.badgeLabel, "Fastest")
        XCTAssertTrue(updatedSpeed.capabilityNote.contains("temperature 0.0"))

        // Verify Gemini API & Vertex AI notes reflect thinkingBudget accurately.
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: gemini.id)
        let geminiSpeed = ModelSpeedSelectorDescriptor.resolve(from: ModelPickerDescriptor.resolve(from: coordinator))
        XCTAssertTrue(geminiSpeed.isSupported)
        XCTAssertTrue(geminiSpeed.capabilityNote.contains("thinkingBudget 1,024"))

        XCTAssertTrue(interaction.setModelSpeedTier(.fastest, for: vertex))
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: vertex.id)
        let vertexSpeed = ModelSpeedSelectorDescriptor.resolve(from: ModelPickerDescriptor.resolve(from: coordinator))
        XCTAssertEqual(vertexSpeed.selectedTier, .fastest)
        XCTAssertTrue(vertexSpeed.capabilityNote.contains("thinkingBudget 0"))
    }

    @MainActor
    func testModelSpeedSelectorUnsupportedProvidersAndMissingEndpointNeverImplyCapability() {
        let coordinator = SurfaceTestSessionCoordinator()
        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)

        // 1. Apple FM default.
        let fmSpeed = ModelSpeedSelectorDescriptor.resolve(from: ModelPickerDescriptor.resolve(from: coordinator))
        XCTAssertFalse(fmSpeed.isSupported)
        XCTAssertTrue(fmSpeed.availableTiers.isEmpty)
        XCTAssertEqual(fmSpeed.badgeLabel, "Not Supported")
        XCTAssertEqual(fmSpeed.currentSelectionLabel, "Provider default")
        XCTAssertNil(fmSpeed.selectedTier)
        XCTAssertFalse(interaction.setActiveModelSpeedTier(.fastest, using: ModelPickerDescriptor.resolve(from: coordinator)))
        XCTAssertTrue(coordinator.upsertCalls.isEmpty)

        // 2. All non-speed presets.
        let unsupportedConfigs: [EndpointConfiguration] = [
            EndpointConfiguration(displayName: "LM Studio", preset: .lmStudio, baseURLString: "http://127.0.0.1:1234/v1", modelIdentifier: "m"),
            EndpointConfiguration(displayName: "Ollama", preset: .ollama, baseURLString: "http://127.0.0.1:11434/v1", modelIdentifier: "llama3.2"),
            EndpointConfiguration(displayName: "MLX LM", preset: .mlxLM, baseURLString: "http://127.0.0.1:8080", modelIdentifier: "mlx"),
            EndpointConfiguration(displayName: "OpenAI-Compat", preset: .openAICompatibleCustom, baseURLString: "https://api.openai.com/v1", modelIdentifier: "gpt-4.1-mini"),
            EndpointConfiguration(displayName: "Codex CLI", preset: .codexCLI, baseURLString: "", modelIdentifier: "gpt-5.4"),
            EndpointConfiguration(displayName: "Claude Code CLI", preset: .claudeCodeCLI, baseURLString: "", modelIdentifier: "sonnet"),
            EndpointConfiguration(displayName: "OpenCode CLI", preset: .openCodeCLI, baseURLString: "", modelIdentifier: "")
        ]
        coordinator.endpointConfigurations = unsupportedConfigs

        for config in unsupportedConfigs {
            coordinator.savedModelSelection = .configuredEndpoint(endpointID: config.id)
            let pickerDesc = ModelPickerDescriptor.resolve(from: coordinator)
            let speedDesc = ModelSpeedSelectorDescriptor.resolve(from: pickerDesc)
            XCTAssertFalse(speedDesc.isSupported, "Preset \(config.preset.rawValue) must not advertise Model Speed tiers")
            XCTAssertTrue(speedDesc.availableTiers.isEmpty)
            XCTAssertEqual(speedDesc.badgeLabel, "Not Supported")
            XCTAssertEqual(speedDesc.currentSelectionLabel, "Provider default")
            XCTAssertFalse(interaction.setModelSpeedTier(.fastest, for: config))
            XCTAssertTrue(coordinator.upsertCalls.isEmpty)
        }

        // 3. Missing selected endpoint ID fails closed without falling back to Apple FM.
        let missingID = UUID()
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: missingID)
        let missingSpeed = ModelSpeedSelectorDescriptor.resolve(from: ModelPickerDescriptor.resolve(from: coordinator))
        XCTAssertFalse(missingSpeed.isSupported)
        XCTAssertTrue(missingSpeed.availableTiers.isEmpty)
        XCTAssertEqual(missingSpeed.badgeLabel, "Unavailable")
        XCTAssertTrue(missingSpeed.capabilityNote.contains("No automatic fallback performed."))
    }

    @MainActor
    func testSaveEditedEndpointClampsUnsupportedSpeedTierToStandard() {
        let coordinator = SurfaceTestSessionCoordinator()
        let custom = EndpointConfiguration(
            displayName: "Custom",
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.test/v1",
            modelIdentifier: "custom-model",
            modelSpeedTier: .standard
        )
        coordinator.endpointConfigurations = [custom]

        let draftState = ModelPickerDraftState()
        draftState.updateDraft(for: custom) { draft in
            draft.modelSpeedTier = .fastest
        }
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)
        XCTAssertTrue(interaction.saveEditedEndpoint(for: custom))
        XCTAssertEqual(coordinator.upsertCalls.last?.config.modelSpeedTier, .standard)
    }

    @MainActor
    func testModelSpeedChoicePersistsThroughModelSwitchController() async throws {
        let endpoint = EndpointConfiguration(
            id: UUID(),
            displayName: "Anthropic Persisted",
            preset: .anthropicAPI,
            baseURLString: "https://api.anthropic.com",
            modelIdentifier: "claude-sonnet-4-6",
            modelSpeedTier: .standard
        )
        let store = InMemoryProviderConfigurationStore(
            initialSelection: .configuredEndpoint(endpointID: endpoint.id),
            initialEndpoints: [endpoint]
        )
        let spyBuilder = SpySpeedTierBackendBuilder()
        let switchController = ModelSwitchController(
            configurationStore: store,
            backendBuilder: spyBuilder
        )
        let readiness = SystemReadinessController()

        _ = await switchController.restoreInitialSelection(readinessController: readiness)
        var updated = endpoint
        updated.modelSpeedTier = .fastest
        let outcome = await switchController.upsertEndpointConfiguration(
            updated,
            apiKey: nil,
            readinessController: readiness
        )

        XCTAssertEqual(outcome.updatedConfiguration.modelSpeedTier, .fastest)
        let persistedEndpoints = await store.loadEndpoints()
        XCTAssertEqual(persistedEndpoints.first(where: { $0.id == endpoint.id })?.modelSpeedTier, .fastest)
        let builtSelection = await spyBuilder.lastBuiltSelection
        let builtEndpoints = await spyBuilder.lastBuiltEndpoints
        XCTAssertEqual(builtSelection, .configuredEndpoint(endpointID: endpoint.id))
        XCTAssertEqual(builtEndpoints.first(where: { $0.id == endpoint.id })?.modelSpeedTier, .fastest)
    }

    @MainActor
    func testModelPickerViewHostsCleanlyWithoutBlurOrModalChrome() throws {
        let coordinator = SurfaceTestSessionCoordinator()
        let anthropic = EndpointConfiguration(
            displayName: "Anthropic Hosted",
            preset: .anthropicAPI,
            baseURLString: "https://api.anthropic.com",
            modelIdentifier: "claude-sonnet-4-6",
            modelSpeedTier: .fastest
        )
        coordinator.endpointConfigurations = [anthropic]
        coordinator.savedModelSelection = .configuredEndpoint(endpointID: anthropic.id)
        coordinator.sessionState = .paused(.networkError)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 780, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hostingView = NSHostingView(
            rootView: ScrollView(.vertical) {
                ModelPickerView(
                    coordinator: coordinator,
                    draftState: ModelPickerDraftState(),
                    theme: .dark
                )
                .padding(12)
            }
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 780, height: 640)
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()

        XCTAssertNil(NSApp?.modalWindow)
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(containsVisualEffectView(in: hostingView))
    }

    @MainActor
    private func containsVisualEffectView(in view: NSView) -> Bool {
        if String(describing: type(of: view)).contains("VisualEffect") {
            return true
        }
        return view.subviews.contains { containsVisualEffectView(in: $0) }
    }
}
