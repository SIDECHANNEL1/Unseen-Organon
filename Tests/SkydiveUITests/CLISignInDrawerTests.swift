import Foundation
import Observation
import os
import SkydiveCore
import SkydiveOrchestrator
import SkydiveUI
import XCTest

private final class StubCLIRuntimeAuthController: CLIRuntimeAuthControlling, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    struct State {
        var snapshots: [CLIRuntimeKind: CLIRuntimeAuthSnapshot] = [:]
        var nextSignOutPhase: [CLIRuntimeKind: CLIRuntimeAuthPhase] = [:]
    }

    func setSnapshot(_ snapshot: CLIRuntimeAuthSnapshot) {
        lock.withLock { $0.snapshots[snapshot.kind] = snapshot }
    }

    func setNextSignOutPhase(_ phase: CLIRuntimeAuthPhase, for kind: CLIRuntimeKind) {
        lock.withLock { $0.nextSignOutPhase[kind] = phase }
    }

    func snapshot(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        lock.withLock {
            $0.snapshots[kind] ?? CLIRuntimeAuthSnapshot(
                kind: kind,
                phase: .signedOut,
                binaryVerification: CLIRuntimeBinaryVerification(isValidOfficialSignature: true),
                isolatedRuntimeDirectoryPath: "/tmp/isolated/\(kind.isolatedDirectoryFolderName)"
            )
        }
    }

    func refreshStatus(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        await snapshot(for: kind)
    }

    func startSignIn(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        let snap = CLIRuntimeAuthSnapshot(
            kind: kind,
            phase: .signingIn(verificationURL: "https://example.com/device", userCode: "ABCD-1234", instructions: "Sign in."),
            binaryVerification: CLIRuntimeBinaryVerification(isValidOfficialSignature: true),
            isolatedRuntimeDirectoryPath: "/tmp/isolated/\(kind.isolatedDirectoryFolderName)"
        )
        setSnapshot(snap)
        return snap
    }

    func cancelSignIn(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        let snap = CLIRuntimeAuthSnapshot(
            kind: kind,
            phase: .signedOut,
            binaryVerification: CLIRuntimeBinaryVerification(isValidOfficialSignature: true),
            isolatedRuntimeDirectoryPath: "/tmp/isolated/\(kind.isolatedDirectoryFolderName)"
        )
        setSnapshot(snap)
        return snap
    }

    func signOut(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        let phase = lock.withLock { $0.nextSignOutPhase.removeValue(forKey: kind) } ?? .signedOut
        let snap = CLIRuntimeAuthSnapshot(
            kind: kind,
            phase: phase,
            binaryVerification: CLIRuntimeBinaryVerification(isValidOfficialSignature: true),
            isolatedRuntimeDirectoryPath: "/tmp/isolated/\(kind.isolatedDirectoryFolderName)"
        )
        setSnapshot(snap)
        return snap
    }
}

private final class RecordingBackendBuilder: ModelBackendBuilding, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    struct State {
        var storeCalls = 0
        var clearCalls = 0
    }

    var storeCalls: Int { lock.withLock { $0.storeCalls } }
    var clearCalls: Int { lock.withLock { $0.clearCalls } }

    func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend {
        FailClosedUnavailableModelBackend(selection: selection, endpoint: nil, failure: ProviderError.authRequired)
    }

    func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
        lock.withLock { $0.storeCalls += 1 }
        return .systemDataProtectionKeychain
    }

    func clearAPIKey(for originURL: URL) async throws {
        lock.withLock { $0.clearCalls += 1 }
    }

    func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
}

@MainActor
@Observable
private final class MinimalDrawerSessionCoordinator: SessionCoordinating {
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
    var selectedSpeechLocale: String = "en_US"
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
    var microphoneAuthorizationState: MicrophoneAuthorizationState = .denied
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    var upsertCalls: [(EndpointConfiguration, String?)] = []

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
        upsertCalls.append((config, apiKey))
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

final class CLISignInDrawerTests: XCTestCase {
    @MainActor
    func testDrawerStateTransitionsAndSignOutErrorNotice() async {
        let controller = StubCLIRuntimeAuthController()
        let state = CLISignInDrawerState(authController: controller, selectedKind: .codexCLI)
        let coordinator = MinimalDrawerSessionCoordinator()

        XCTAssertEqual(state.currentSnapshot().phase, .unknown)

        await state.refreshStatus()
        XCTAssertEqual(state.currentSnapshot().phase, .signedOut)

        await state.startSignIn()
        if case .signingIn(let url, let code, _) = state.currentSnapshot().phase {
            XCTAssertEqual(url, "https://example.com/device")
            XCTAssertEqual(code, "ABCD-1234")
        } else {
            XCTFail("Expected .signingIn phase")
        }

        await state.cancelSignIn()
        XCTAssertEqual(state.currentSnapshot().phase, .signedOut)

        // Simulate signed-in + successful sign-out
        controller.setSnapshot(
            CLIRuntimeAuthSnapshot(
                kind: .claudeCodeCLI,
                phase: .signedIn(accountSummary: "Claude Pro"),
                isolatedRuntimeDirectoryPath: "/tmp/isolated/claude-runtime-config"
            )
        )
        state.selectRuntime(.claudeCodeCLI)
        await state.refreshStatus()
        XCTAssertEqual(state.currentSnapshot().phase, .signedIn(accountSummary: "Claude Pro"))
        await state.signOut()
        XCTAssertEqual(state.currentSnapshot().phase, .signedOut)
        XCTAssertTrue(state.inlineNotice?.contains("Signed out") == true)

        // M4A-B6: Failed sign-out reports an error notice, never success
        controller.setNextSignOutPhase(.error("logout RPC failed"), for: .claudeCodeCLI)
        await state.signOut()
        XCTAssertEqual(state.currentSnapshot().phase, .error("logout RPC failed"))
        XCTAssertTrue(state.inlineNotice?.lowercased().contains("failed") == true)
        XCTAssertFalse(state.inlineNotice?.contains("Signed out") == true)

        controller.setNextSignOutPhase(.runtimeInvalid(reason: "bad signature"), for: .claudeCodeCLI)
        await state.signOut()
        XCTAssertTrue(state.inlineNotice?.lowercased().contains("blocked") == true)
        XCTAssertFalse(state.inlineNotice?.contains("Signed out") == true)

        // Passive add adds endpoints without changing selection away from Apple FM
        state.addPassivePresetEndpoint(for: .codexCLI, to: coordinator)
        state.addPassivePresetEndpoint(for: .claudeCodeCLI, to: coordinator)
        XCTAssertEqual(coordinator.savedModelSelection, .appleFoundationModels)
        XCTAssertEqual(Set(coordinator.endpointConfigurations.map(\.preset)), Set([.codexCLI, .claudeCodeCLI]))
    }

    @MainActor
    func testModelPickerCLIKeyButtonHiddenURLRejectedAndSwitchControllerRejectsKeyMutation() async {
        let coordinator = MinimalDrawerSessionCoordinator()
        let initialDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        // First-launch passive rows remain strictly LM Studio, Ollama, MLX LM
        XCTAssertEqual(initialDescriptor.endpointRows.map(\.configuration.preset), [.lmStudio, .ollama, .mlxLM])
        XCTAssertTrue(initialDescriptor.endpointRows.allSatisfy(\.showsClearStoredKeyButton))

        let codex = ModelPickerDescriptor.passivePresetTemplate(for: .codexCLI)!
        let claude = ModelPickerDescriptor.passivePresetTemplate(for: .claudeCodeCLI)!
        coordinator.endpointConfigurations = [codex, claude]

        // M4A-A3: Clear Stored Key hidden for CLI presets
        let cliDescriptor = ModelPickerDescriptor.resolve(from: coordinator)
        for row in cliDescriptor.endpointRows where row.configuration.preset.isCLIRuntimePreset {
            XCTAssertFalse(row.showsClearStoredKeyButton)
        }

        let codexProv = ModelPickerDescriptor.resolveProvenance(for: codex, ollamaLocality: nil)
        XCTAssertEqual(codexProv.brainOrDestinationLabel, "Codex CLI (gpt-5.4) -> OpenAI (ChatGPT)")
        XCTAssertEqual(codexProv.payerLabel, "ChatGPT Subscription (Codex CLI)")
        XCTAssertTrue(codexProv.transmitsExternally)

        let claudeProv = ModelPickerDescriptor.resolveProvenance(for: claude, ollamaLocality: nil)
        XCTAssertEqual(claudeProv.brainOrDestinationLabel, "Claude Code CLI (sonnet) -> Anthropic (Claude)")
        XCTAssertEqual(claudeProv.payerLabel, "Claude Subscription (Claude Code CLI)")
        XCTAssertTrue(claudeProv.transmitsExternally)

        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)

        // M4A-A2: Non-empty URL rejected on save for CLI preset
        draftState.updateDraft(for: codex) {
            $0.baseURLString = "https://api.openai.com/v1"
            $0.modelIdentifier = "gpt-5.4"
        }
        XCTAssertFalse(interaction.saveEditedEndpoint(for: codex))

        // Valid empty URL saves with apiKey == nil even if draft contains text
        draftState.updateDraft(for: codex) {
            $0.baseURLString = ""
            $0.modelIdentifier = "gpt-5.4"
            $0.apiKeyInput = "should-be-ignored"
        }
        XCTAssertTrue(interaction.saveEditedEndpoint(for: codex))
        XCTAssertNil(coordinator.upsertCalls.last?.1)

        // M4A-A3: clearStoredAPIKey rejected for CLI preset
        let countBefore = coordinator.upsertCalls.count
        interaction.clearStoredAPIKey(for: codex)
        XCTAssertEqual(coordinator.upsertCalls.count, countBefore)

        // M4A-A3: ModelSwitchController rejects Keychain key mutations for CLI presets
        let recordingBuilder = RecordingBackendBuilder()
        let switchController = ModelSwitchController(
            configurationStore: InMemoryProviderConfigurationStore(),
            backendBuilder: recordingBuilder
        )
        let readiness = SystemReadinessController()
        _ = await switchController.upsertEndpointConfiguration(
            codex,
            apiKey: "dummy-test-key",
            readinessController: readiness
        )
        _ = await switchController.upsertEndpointConfiguration(
            claude,
            apiKey: "",
            readinessController: readiness
        )
        XCTAssertEqual(recordingBuilder.storeCalls, 0)
        XCTAssertEqual(recordingBuilder.clearCalls, 0)
        let keychainErr = await switchController.lastKeychainErrorDescription
        XCTAssertNotNil(keychainErr)
    }

    @MainActor
    func testNilAuthControllerShowsUnavailableErrorNeverSignedOut() async {
        let state = CLISignInDrawerState(authController: nil, selectedKind: .codexCLI)
        if case .error = state.currentSnapshot().phase {} else {
            XCTFail("Expected .error when authController is nil, got \(state.currentSnapshot().phase)")
        }
        await state.refreshStatus()
        if case .error = state.currentSnapshot().phase {} else { XCTFail("Expected .error on refreshStatus") }
        await state.startSignIn()
        if case .error = state.currentSnapshot().phase {} else { XCTFail("Expected .error on startSignIn") }
        await state.cancelSignIn()
        if case .error = state.currentSnapshot().phase {} else { XCTFail("Expected .error on cancelSignIn") }
        await state.signOut()
        if case .error = state.currentSnapshot().phase {} else { XCTFail("Expected .error on signOut") }
        XCTAssertNotEqual(state.currentSnapshot().phase, .signedOut)
    }

    @MainActor
    func testModelPickerAndSwitchControllerRejectSecretAndInvalidModelIDsAndRollBack() async {
        let coordinator = MinimalDrawerSessionCoordinator()
        let codex = ModelPickerDescriptor.passivePresetTemplate(for: .codexCLI)!
        coordinator.endpointConfigurations = [codex]
        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)

        let badModelIDs = [
            "sk-1234567890",
            "sk-ant-api03-1234",
            "AIzaSyDummyKey",
            "ghp_1234567890",
            "xoxb-123456",
            "Bearer secret-value",
            "gpt 5.4",
            "gpt-5.4\n",
            "gpt-5.4\t"
        ]
        for bad in badModelIDs {
            draftState.updateDraft(for: codex) {
                $0.baseURLString = ""
                $0.modelIdentifier = bad
            }
            XCTAssertFalse(interaction.saveEditedEndpoint(for: codex), "Expected save rejection for \(bad)")
            XCTAssertTrue(coordinator.upsertCalls.isEmpty)
            XCTAssertFalse(draftState.inlineStatusNotice?.contains("Saved") == true)

            draftState.newCustomEndpointDraft.baseURLString = "https://api.example.com/v1"
            draftState.newCustomEndpointDraft.modelIdentifier = bad
            XCTAssertNil(interaction.addCustomEndpointFromDraft(), "Expected add rejection for \(bad)")
            XCTAssertTrue(coordinator.upsertCalls.isEmpty)
        }

        // ModelSwitchController rejects invalid/secret model IDs BEFORE mutating in-memory endpoints
        let store = InMemoryProviderConfigurationStore(initialEndpoints: [codex])
        let switchController = ModelSwitchController(configurationStore: store, backendBuilder: RecordingBackendBuilder())
        let readiness = SystemReadinessController()
        for bad in badModelIDs {
            var badEp = codex
            badEp.modelIdentifier = bad
            let outcome = await switchController.upsertEndpointConfiguration(badEp, apiKey: nil, readinessController: readiness)
            XCTAssertEqual(outcome.endpoints.first?.modelIdentifier, codex.modelIdentifier)
            let err = await switchController.lastEndpointsPersistenceErrorDescription
            XCTAssertNotNil(err)
        }

        // Non-retryable ProviderConfigurationStore rejection rolls back in-memory endpoints
        actor RejectingConfigStore: ProviderConfigurationStoring {
            var saved: [EndpointConfiguration]
            init(_ initial: [EndpointConfiguration]) { self.saved = initial }
            func loadSavedSelection() async -> SavedModelSelection? { nil }
            func loadSavedSelectionResult() async -> PersistedSelectionLoadResult {
                PersistedSelectionLoadResult(selection: nil, errorDescription: nil)
            }
            func saveSelection(_ selection: SavedModelSelection) async throws {}
            func loadEndpoints() async -> [EndpointConfiguration] { saved }
            func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
                PersistedEndpointsLoadResult(endpoints: saved, errorDescription: nil)
            }
            func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
                throw ModelSwitchController.credentialsRejectedErrorForTesting("rejected by store")
            }
        }
        let rejectingStore = RejectingConfigStore([codex])
        let rollbackController = ModelSwitchController(configurationStore: rejectingStore, backendBuilder: RecordingBackendBuilder())
        var editedValid = codex
        editedValid.modelIdentifier = "gpt-5.4-mini"
        let rollbackOutcome = await rollbackController.upsertEndpointConfiguration(editedValid, apiKey: nil, readinessController: readiness)
        XCTAssertEqual(rollbackOutcome.endpoints, [codex])
        let rollbackErr = await rollbackController.lastEndpointsPersistenceErrorDescription
        XCTAssertNotNil(rollbackErr)
    }

    func testQuotaOrRateLimitedReadinessPreservedInSystemReadinessAndFailClosedBackend() async {
        XCTAssertEqual(
            SystemReadinessController.sessionState(for: .quotaOrRateLimited(retryAfterSeconds: 30)),
            .paused(.quotaOrRateLimited)
        )
        let backend = FailClosedUnavailableModelBackend(
            selection: .appleFoundationModels,
            endpoint: nil,
            failure: ProviderError.quotaOrRateLimited(retryAfterSeconds: 12.1)
        )
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .quotaOrRateLimited(retryAfterSeconds: 13))
    }

    @MainActor
    func testSaveEditedEndpointShowsSavingUntilPersisted() {
        let coordinator = MinimalDrawerSessionCoordinator()
        let codex = ModelPickerDescriptor.passivePresetTemplate(for: .codexCLI)!
        coordinator.endpointConfigurations = [codex]
        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)
        draftState.updateDraft(for: codex) {
            $0.baseURLString = ""
            $0.modelIdentifier = "gpt-5.4-mini"
        }
        XCTAssertTrue(interaction.saveEditedEndpoint(for: codex))
        XCTAssertEqual(draftState.inlineStatusNotice, "Saving \(codex.displayName)\u{2026}")
    }
}
