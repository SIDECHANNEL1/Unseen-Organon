import CoreGraphics
import Foundation
import SkydiveAudio
import SkydiveCore
import SkydiveOrchestrator
import XCTest
import os

// MARK: - Deterministic Offline Test Doubles for SystemReadinessTests

private struct ReadinessPermissionBox: Sendable {
    var grants: [PermissionKind: Bool]
    var hasMicHardware: Bool
    var openedTargets: [SettingsNavigationTarget]
}

private final class ReadinessPermissionChecker: PermissionChecking, Sendable {
    private let lock: OSAllocatedUnfairLock<ReadinessPermissionBox>

    init(
        grants: [PermissionKind: Bool] = [
            .screenRecording: true,
            .accessibility: true,
            .inputMonitoring: true,
            .microphone: true
        ],
        hasMicHardware: Bool = true
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: ReadinessPermissionBox(
                grants: grants,
                hasMicHardware: hasMicHardware,
                openedTargets: []
            )
        )
    }

    func setGranted(_ granted: Bool, for kind: PermissionKind) {
        lock.withLock { $0.grants[kind] = granted }
    }

    func setHasMicHardware(_ available: Bool) {
        lock.withLock { $0.hasMicHardware = available }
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

private struct StubAvailabilityProvider: AvailabilityProviding, Sendable {
    let result: Result<Int?, ModelUnavailableReason>

    func currentAppleFMAvailability() -> Result<Int?, ModelUnavailableReason> {
        result
    }
}

private actor ConfigurableOllamaClassifier: OllamaLocalityClassifying {
    private var statusByModelTag: [String: OllamaLocalityStatus]
    private var defaultStatus: OllamaLocalityStatus
    private(set) var classifiedQueries: [(baseURL: String, modelTag: String)] = []

    init(
        statusByModelTag: [String: OllamaLocalityStatus] = [:],
        defaultStatus: OllamaLocalityStatus = .externalUnverifiedRoute(reason: "Unverified in stub")
    ) {
        self.statusByModelTag = statusByModelTag
        self.defaultStatus = defaultStatus
    }

    func setStatus(_ status: OllamaLocalityStatus, for modelTag: String) {
        statusByModelTag[modelTag] = status
    }

    func classify(baseURL: URL, modelTag: String) async -> OllamaLocalityStatus {
        classifiedQueries.append((baseURL: baseURL.absoluteString, modelTag: modelTag))
        if let explicit = statusByModelTag[modelTag] {
            return explicit
        }
        return defaultStatus
    }
}

private actor SpyCapabilityProber: ConnectionCapabilityProbing {
    private var nextResultByEndpoint: [UUID: ConnectionProbeResult] = [:]
    private(set) var probedEndpointIDs: [UUID] = []

    func setResult(_ result: ConnectionProbeResult, for endpointID: UUID) {
        nextResultByEndpoint[endpointID] = result
    }

    func probe(
        configuration: EndpointConfiguration,
        abortToken: AbortToken
    ) async -> ConnectionProbeResult {
        probedEndpointIDs.append(configuration.id)
        if let configured = nextResultByEndpoint[configuration.id] {
            return configured
        }
        return ConnectionProbeResult(
            endpointID: configuration.id,
            checkedAt: Date(timeIntervalSince1970: 1_750_000_000),
            reachable: true,
            httpStatusCode: 200,
            detectedAcceptsStillImages: configuration.effectiveAcceptsStillImages,
            detectedStructuredOutput: .jsonSchema,
            latencyMs: 18
        )
    }
}

private actor SpyEvalRecorder: EvalRecording {
    private var enabled: Bool
    private(set) var enableHistory: [Bool] = []
    private(set) var recordedEntries: [EvalRunRecord] = []

    init(initiallyEnabled: Bool = false) {
        self.enabled = initiallyEnabled
    }

    func setEnabled(_ enabled: Bool) async {
        self.enabled = enabled
        enableHistory.append(enabled)
    }

    func isEnabled() async -> Bool {
        enabled
    }

    func record(_ entry: EvalRunRecord) async throws {
        guard enabled else {
            return
        }
        recordedEntries.append(entry)
    }
}

private actor ReadinessPerceptionCapturer: PerceptionCapturing {
    private let candidates: [CandidateElement]
    private(set) var captureCount: Int = 0

    init(candidates: [CandidateElement] = []) {
        self.candidates = candidates
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        captureCount += 1
        let stamped = candidates.map { item -> CandidateElement in
            var copy = item
            copy.snapshotEpoch = epoch
            return copy
        }
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: 5200,
            frontmostBundleID: "app.skydive.readiness-target",
            frontmostAppName: "ReadinessTarget",
            windowID: 88,
            windowTitle: "Main",
            isPartialSnapshot: false,
            candidates: stamped,
            roiCrop: nil
        )
    }
}

private actor ReadinessMotorExecutor: MotorExecuting {
    private(set) var executedCount: Int = 0

    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        if abortToken.isAborted {
            return .aborted(nil)
        }
        executedCount += 1
        return .executed(
            MotorDispatchRecord(
                stepIndex: stepIndex,
                kind: .axPerformPress,
                emittedAtContinuousTicks: MonotonicTime.nowTicks()
            )
        )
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

private struct ReadinessBackendBox: Sendable {
    var readiness: BackendReadiness
    var badge: ProvenanceBadge
    var decision: StepDecision
    var receivedTurnCount: Int = 0
}

private final class ReadinessMockBackend: ModelBackend, Sendable {
    let id: BackendID
    let latencyClass: BackendLatencyClass
    private let lock: OSAllocatedUnfairLock<ReadinessBackendBox>

    init(
        id: BackendID = .appleFoundationModels,
        latencyClass: BackendLatencyClass = .classBLocalOrFM,
        readiness: BackendReadiness = .ready,
        badge: ProvenanceBadge = .appleFoundationModelsDefault,
        decision: StepDecision = StepDecision(mode: .done, replyText: "完了しました。")
    ) {
        self.id = id
        self.latencyClass = latencyClass
        self.lock = OSAllocatedUnfairLock(
            initialState: ReadinessBackendBox(
                readiness: readiness,
                badge: badge,
                decision: decision
            )
        )
    }

    func setReadiness(_ readiness: BackendReadiness) {
        lock.withLock { $0.readiness = readiness }
    }

    func receivedTurnCount() -> Int {
        lock.withLock { $0.receivedTurnCount }
    }

    func probeReadiness() async -> BackendReadiness {
        lock.withLock { $0.readiness }
    }

    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: (id == .appleFoundationModels) ? .generable : .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 4_096,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        lock.withLock { $0.badge }
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        120
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        let decision = lock.withLock { state -> StepDecision in
            state.receivedTurnCount += 1
            return state.decision
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.completed(decision, promptTokens: 120))
            continuation.finish()
        }
    }

    func cancelActiveTurn() async {}
}

private actor ReadinessConfigStore: ProviderConfigurationStoring {
    private var selection: SavedModelSelection?
    private var endpoints: [EndpointConfiguration]

    init(
        selection: SavedModelSelection? = nil,
        endpoints: [EndpointConfiguration] = []
    ) {
        self.selection = selection
        self.endpoints = endpoints
    }

    func loadSavedSelection() async -> SavedModelSelection? {
        selection
    }

    func loadSavedSelectionResult() async -> PersistedSelectionLoadResult {
        PersistedSelectionLoadResult(selection: selection, errorDescription: nil)
    }

    func saveSelection(_ selection: SavedModelSelection) async throws {
        self.selection = selection
    }

    func loadEndpoints() async -> [EndpointConfiguration] {
        endpoints
    }

    func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
        PersistedEndpointsLoadResult(endpoints: endpoints, errorDescription: nil)
    }

    func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
        self.endpoints = endpoints
    }
}

private actor ReadinessBackendBuilder: ModelBackendBuilding {
    private let appleFM: any ModelBackend
    private var endpointBackends: [UUID: any ModelBackend]

    init(
        appleFM: any ModelBackend,
        endpointBackends: [UUID: any ModelBackend] = [:]
    ) {
        self.appleFM = appleFM
        self.endpointBackends = endpointBackends
    }

    func register(_ backend: any ModelBackend, for endpointID: UUID) {
        endpointBackends[endpointID] = backend
    }

    func makeBackend(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> any ModelBackend {
        switch selection {
        case .appleFoundationModels:
            return appleFM
        case .configuredEndpoint(let endpointID):
            guard endpoints.contains(where: { $0.id == endpointID }),
                  let resolved = endpointBackends[endpointID] else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            return resolved
        }
    }

    func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
        .systemDataProtectionKeychain
    }

    func clearAPIKey(for originURL: URL) async throws {}

    func currentKeychainMode() async -> KeychainPersistenceMode {
        .systemDataProtectionKeychain
    }
}

private actor ReadinessAudioSpy: AudioSessionControlling {
    private(set) var startedLocales: [String] = []
    private(set) var stopListeningCalls: Int = 0
    private(set) var stopSpeakingCalls: Int = 0

    func startListening(localeIdentifier: String) async {
        startedLocales.append(localeIdentifier)
    }

    func stopListening() async {
        stopListeningCalls += 1
    }

    func setMicrophoneMuted(_ isMuted: Bool) async {}

    func stopSpeakingImmediately() async {
        stopSpeakingCalls += 1
    }
}

// MARK: - SystemReadinessTests

final class SystemReadinessTests: XCTestCase {
    @MainActor
    func testLaunchTimeDenialSnapshotAndExactSection6_2LabelsAndPrivacyNavigation() async {
        let permissions = ReadinessPermissionChecker(
            grants: [
                .screenRecording: false,
                .accessibility: false,
                .inputMonitoring: false,
                .microphone: false
            ],
            hasMicHardware: false
        )
        let speechProbe = SpeechReadinessProbe(
            supportedLocalesReader: { ["ja_JP", "en_US"] },
            installedLocalesReader: { ["en_US"] }
        )
        let controller = SystemReadinessController(
            permissionChecker: permissions,
            speechAssets: speechProbe,
            availabilityProvider: StubAvailabilityProvider(result: .failure(.appleIntelligenceNotEnabled))
        )

        let appleFM = ReadinessMockBackend(id: .appleFoundationModels, readiness: .ready)
        let snapshot = await controller.evaluate(
            backend: appleFM,
            selection: .appleFoundationModels,
            endpoints: [],
            selectedSpeechLocale: "ja_JP"
        )

        XCTAssertTrue(snapshot.hasLaunchRequiredPermissionDenial)
        XCTAssertEqual(snapshot.launchDeniedRequiredPermissions, [.screenRecording, .accessibility])
        XCTAssertEqual(snapshot.launchDeniedOptionalPermissions, [.inputMonitoring, .microphone])
        XCTAssertFalse(snapshot.isScreenRecordingGranted)
        XCTAssertFalse(snapshot.isAccessibilityGranted)
        XCTAssertFalse(snapshot.isInputMonitoringGranted)
        XCTAssertFalse(snapshot.isMicrophoneGranted)
        XCTAssertFalse(snapshot.hasAudioInputDevice)
        XCTAssertFalse(snapshot.speech.isSelectedLocaleInstalled)
        XCTAssertFalse(snapshot.speech.isVoiceReady)

        // Verify exact §6.2 labels for every TCC permission denial.
        let expectedBannerByPermission: [(PermissionKind, String)] = [
            (.screenRecording, "Screen Recording Access Required"),
            (.accessibility, "Accessibility Access Required"),
            (.inputMonitoring, "Input Monitoring Access Required"),
            (.microphone, "Microphone Access Required")
        ]
        for (kind, expectedBanner) in expectedBannerByPermission {
            let presentation = snapshot.permissionDenialPresentation(for: kind)
            XCTAssertEqual(presentation?.hudPill, "Paused: Permission Needed")
            XCTAssertEqual(presentation?.inlineBannerTitle, expectedBanner)
            XCTAssertEqual(presentation?.controlLabels, ["Open Privacy Settings", "Resume"])
        }

        // Verify AvailabilityProviding override surfaces `appleIntelligenceNotEnabled` with exact §6.2 strings.
        XCTAssertEqual(snapshot.backendReadiness, .unavailable(.appleIntelligenceNotEnabled))
        let aiPresentation = snapshot.blockingBackendPresentation()
        XCTAssertEqual(aiPresentation?.hudPill, "Paused: Model Unavailable")
        XCTAssertEqual(
            aiPresentation?.inlineBannerTitle,
            "Apple Intelligence Disabled (appleIntelligenceNotEnabled)"
        )
        XCTAssertEqual(
            aiPresentation?.controlLabels,
            ["Open System Settings", "Select Model…"]
        )

        // Verify action attempt under initial Accessibility denial blocks cleanly and routes `[ Open Privacy Settings ]`.
        let coordinator = SessionCoordinator(
            perception: ReadinessPerceptionCapturer(),
            backend: ReadinessMockBackend(
                id: .appleFoundationModels,
                readiness: .unavailable(.appleIntelligenceNotEnabled)
            ),
            motorExecutor: ReadinessMotorExecutor(),
            permissionChecker: permissions,
            speechAssets: speechProbe
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        uiStore.refreshSystemReadiness()
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.permissionStatuses[.screenRecording], false)
        XCTAssertEqual(uiStore.permissionStatuses[.accessibility], false)

        uiStore.submitUserText("Step 1 をクリック")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.permissionRevoked(.accessibility)))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Permission Needed")
        XCTAssertEqual(uiStore.statePresentation.inlineBannerTitle, "Accessibility Access Required")

        uiStore.handleInlineControl(.openPrivacySettings)
        await uiStore.flushCommands()
        XCTAssertEqual(permissions.openedTargets(), [.permission(.accessibility)])

        // Grant Accessibility, probe readiness -> surfaces `appleIntelligenceNotEnabled`, `[ Open System Settings ]` navigates to `.appleIntelligence`.
        permissions.setGranted(true, for: .accessibility)
        uiStore.handleInlineControl(.recheckReadiness)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.appleIntelligenceNotEnabled)))

        uiStore.handleInlineControl(.openSystemSettings)
        await uiStore.flushCommands()
        XCTAssertEqual(permissions.openedTargets(), [.permission(.accessibility), .appleIntelligence])
    }

    @MainActor
    func testStartWithTextOnlySucceedsWithZeroMicHardwareAndHonestFailClosedSpeechInstall() async {
        let permissions = ReadinessPermissionChecker(
            grants: [
                .screenRecording: true,
                .accessibility: true,
                .inputMonitoring: false,
                .microphone: false
            ],
            hasMicHardware: false
        )
        let speechProbe = SpeechReadinessProbe(
            supportedLocalesReader: { ["ja_JP", "en_US"] },
            installedLocalesReader: { ["en_US"] }
        )
        let backend = ReadinessMockBackend(
            id: .openAICompatible(endpointID: UUID()),
            latencyClass: .classADirectAPI,
            readiness: .ready,
            badge: ProvenanceBadge(
                brainLabel: "Custom -> api.example.test",
                payerLabel: "User API Key",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: true
            ),
            decision: StepDecision(mode: .done, replyText: "テキストモードで完了しました。")
        )

        let coordinator = SessionCoordinator(
            perception: ReadinessPerceptionCapturer(),
            backend: backend,
            motorExecutor: ReadinessMotorExecutor(),
            permissionChecker: permissions,
            speechAssets: speechProbe,
            selectedSpeechLocale: "ja_JP"
        )
        let uiStore = SessionUIStore(coordinator: coordinator)

        // `[ Start with Text Only ]` completes onboarding and lands in `.idle` Text Mode with 0 mic devices.
        uiStore.startWithTextOnly()
        await uiStore.flushCommands()

        XCTAssertTrue(uiStore.hasCompletedInitialOnboarding)
        XCTAssertFalse(uiStore.hasAudioInputDevice)
        XCTAssertEqual(uiStore.inputModality, .text)
        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Idle")

        uiStore.submitUserText("状態を確認して")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertEqual(backend.receivedTurnCount(), 1)

        // Grant Microphone TCC while `ja_JP` remains uninstalled -> Voice Mode pauses in `.speechAssetMissing("ja_JP")`.
        permissions.setGranted(true, for: .microphone)
        uiStore.toggleInputModality()
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Speech Pack Needed")
        XCTAssertEqual(
            uiStore.statePresentation.inlineBannerTitle,
            "On-Device Speech Pack Required (ja_JP)"
        )
        XCTAssertEqual(
            uiStore.statePresentation.controlLabels,
            ["Install Speech Pack", "Switch to Text (⌘D)"]
        )

        // Direct `requestSpeechPackInstall` in M1 fails closed honestly and stays paused on missing speech pack.
        uiStore.requestSpeechPackInstall(locale: "ja_JP")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))

        // Selecting an already-installed speech locale (`en_US`) while paused on `.speechAssetMissing` activates Voice Mode cleanly.
        uiStore.setSelectedSpeechLocale("en_US")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.selectedSpeechLocale, "en_US")
        XCTAssertEqual(uiStore.inputModality, .voice)
        XCTAssertEqual(uiStore.sessionState, .listening)

        // Switching locale back to uninstalled `ja_JP` while `.listening` stops listening and enters `.speechAssetMissing("ja_JP")`.
        uiStore.setSelectedSpeechLocale("ja_JP")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))

        // `[ Switch to Text (⌘D) ]` returns cleanly to `.idle` Text Mode.
        uiStore.handleInlineControl(.switchToTextCmdD)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.inputModality, .text)
        XCTAssertEqual(uiStore.sessionState, .idle)
    }

    @MainActor
    func testOllamaUnverifiedAndCloudRoutesEnforceAcknowledgementGateAndKeepHonestProvenance() async {
        // Verify all 5 named cloud tags in DESIGN.md §3.5.3 classify as cloud-routed.
        let namedCloudTags = [
            "qwen3-coder:480b-cloud",
            "gpt-oss:120b-cloud",
            "gpt-oss:20b-cloud",
            "deepseek-v3.1:671b-cloud",
            "glm-4.6:cloud"
        ]
        for cloudTag in namedCloudTags {
            XCTAssertTrue(
                FailClosedOllamaTagClassifier.isCloudRoutedOllamaTag(cloudTag),
                "Expected \(cloudTag) to match cloud-routed Ollama tag detector"
            )
        }
        XCTAssertFalse(FailClosedOllamaTagClassifier.isCloudRoutedOllamaTag("llama3.2:3b"))

        let ollamaEndpoint = EndpointConfiguration(
            displayName: "Ollama",
            preset: .ollama,
            baseURLString: "http://127.0.0.1:11434/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "llama3.2:3b",
            externalRouteAcknowledged: false
        )
        let ollamaBackend = ReadinessMockBackend(
            id: .openAICompatible(endpointID: ollamaEndpoint.id),
            latencyClass: .classBLocalOrFM,
            readiness: .ready,
            badge: ProvenanceBadge(
                brainLabel: "Ollama -> 127.0.0.1:11434",
                payerLabel: "Local Hardware",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: false
            ),
            decision: StepDecision(mode: .done, replyText: "Ollama 完了。")
        )
        let appleFM = ReadinessMockBackend(
            id: .appleFoundationModels,
            readiness: .unavailable(.modelNotReady)
        )

        let classifier = ConfigurableOllamaClassifier(
            statusByModelTag: [
                "llama3.2:3b": .externalUnverifiedRoute(reason: "/api/show timed out"),
                "qwen3-coder:480b-cloud": .externalOllamaCloud(reason: "-cloud tag")
            ]
        )
        let perception = ReadinessPerceptionCapturer()
        let motor = ReadinessMotorExecutor()
        let configStore = ReadinessConfigStore(
            selection: nil,
            endpoints: [ollamaEndpoint]
        )
        let builder = ReadinessBackendBuilder(
            appleFM: appleFM,
            endpointBackends: [ollamaEndpoint.id: ollamaBackend]
        )

        let coordinator = SessionCoordinator(
            configurationStore: configStore,
            backendBuilder: builder,
            perception: perception,
            motorExecutor: motor,
            permissionChecker: ReadinessPermissionChecker(),
            ollamaClassifier: classifier
        )
        let uiStore = SessionUIStore(coordinator: coordinator)

        // 1. Selecting unverified Ollama endpoint gates immediately into `.paused(.modelChanged)` with external-hop warning.
        uiStore.selectModel(.configuredEndpoint(endpointID: ollamaEndpoint.id))
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.sessionState, .paused(.modelChanged))
        XCTAssertEqual(
            uiStore.ollamaLocalityStatuses[ollamaEndpoint.id],
            .externalUnverifiedRoute(reason: "/api/show timed out")
        )
        XCTAssertTrue(uiStore.provenanceBadge.transmitsExternally)
        XCTAssertEqual(uiStore.provenanceBadge.externalHopWarning, "External: Unverified Ollama Route")
        XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "Text + AX/OCR")

        // 2. Attempting `[ Resume ]` or `submitUserText` BEFORE acknowledging external route is strictly blocked.
        uiStore.resumeSession()
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelChanged))

        uiStore.submitUserText("画面を確認して")
        await uiStore.flushCommands()
        let capturesWhileBlocked = await perception.captureCount
        XCTAssertEqual(uiStore.sessionState, .paused(.modelChanged))
        XCTAssertEqual(capturesWhileBlocked, 0, "Blocked unacknowledged external Ollama turn must not capture or send")
        XCTAssertEqual(ollamaBackend.receivedTurnCount(), 0)

        // 3. Explicit acknowledgement persists consent, keeps external-hop disclosure in Provenance, and unblocks `[ Resume ]`.
        uiStore.acknowledgeExternalRoute(for: ollamaEndpoint.id)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.endpointConfigurations.first?.externalRouteAcknowledged, true)
        XCTAssertEqual(uiStore.provenanceBadge.externalHopWarning, "External: Unverified Ollama Route")
        XCTAssertTrue(uiStore.provenanceBadge.transmitsExternally)

        uiStore.resumeSession()
        await uiStore.flushCommands()
        let capturesAfterAck = await perception.captureCount
        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertEqual(capturesAfterAck, 1)
        XCTAssertEqual(ollamaBackend.receivedTurnCount(), 1)

        // 4. Editing the endpoint's model tag to a `-cloud` tag clears stale acknowledgement and re-arms the gate.
        var editedCloudConfig = uiStore.endpointConfigurations[0]
        editedCloudConfig.modelIdentifier = "qwen3-coder:480b-cloud"
        uiStore.upsertEndpointConfiguration(editedCloudConfig, apiKey: nil)
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.endpointConfigurations.first?.externalRouteAcknowledged, false)
        XCTAssertEqual(
            uiStore.ollamaLocalityStatuses[ollamaEndpoint.id],
            .externalOllamaCloud(reason: "-cloud tag")
        )
        XCTAssertEqual(uiStore.provenanceBadge.externalHopWarning, "External: Ollama Cloud")
        XCTAssertEqual(uiStore.sessionState, .paused(.modelChanged))
    }

    @MainActor
    func testM1bUIStoreSafeDefaultsAndFullCommandRouting() async {
        let endpoint = EndpointConfiguration(
            displayName: "Local Ollama",
            preset: .ollama,
            baseURLString: "http://127.0.0.1:11434/v1",
            modelIdentifier: "qwen2.5-vl:7b",
            externalRouteAcknowledged: true
        )
        let backend = ReadinessMockBackend(
            id: .openAICompatible(endpointID: endpoint.id),
            latencyClass: .classBLocalOrFM,
            readiness: .ready,
            badge: ProvenanceBadge(
                brainLabel: "Ollama -> 127.0.0.1:11434",
                payerLabel: "Local Hardware",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: false
            )
        )
        let appleFM = ReadinessMockBackend(
            id: .appleFoundationModels,
            readiness: .unavailable(.deviceNotEligible)
        )

        let permissions = ReadinessPermissionChecker()
        let prober = SpyCapabilityProber()
        let expectedProbeResult = ConnectionProbeResult(
            endpointID: endpoint.id,
            checkedAt: Date(timeIntervalSince1970: 1_760_000_000),
            reachable: true,
            httpStatusCode: 200,
            detectedAcceptsStillImages: true,
            detectedStructuredOutput: .jsonSchema,
            ollamaLocality: .verifiedLocal(digest: "sha256:abc123"),
            latencyMs: 14
        )
        await prober.setResult(expectedProbeResult, for: endpoint.id)

        let evalSpy = SpyEvalRecorder(initiallyEnabled: false)
        let audioSpy = ReadinessAudioSpy()
        let configStore = ReadinessConfigStore(selection: nil, endpoints: [endpoint])
        let builder = ReadinessBackendBuilder(
            appleFM: appleFM,
            endpointBackends: [endpoint.id: backend]
        )
        let classifier = ConfigurableOllamaClassifier(
            statusByModelTag: ["qwen2.5-vl:7b": .verifiedLocal(digest: "sha256:abc123")]
        )

        let coordinator = SessionCoordinator(
            configurationStore: configStore,
            backendBuilder: builder,
            perception: ReadinessPerceptionCapturer(),
            motorExecutor: ReadinessMotorExecutor(),
            permissionChecker: permissions,
            speechAssets: SpeechReadinessProbe(
                supportedLocalesReader: { ["ja_JP", "en_US"] },
                installedLocalesReader: { ["ja_JP", "en_US"] }
            ),
            audioController: audioSpy,
            ollamaClassifier: classifier,
            capabilityProber: prober,
            evalRecorder: evalSpy
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        // 1. Verify safe defaults on fresh store.
        XCTAssertEqual(uiStore.selectedSpeechLocale, "ja_JP")
        XCTAssertEqual(uiStore.savedModelSelection, .appleFoundationModels)
        XCTAssertEqual(uiStore.summonShortcut, .defaultControlSpace)
        XCTAssertEqual(uiStore.initialInputModalityPreference, .text)
        XCTAssertNil(uiStore.ttsVoiceIdentifier)
        XCTAssertEqual(uiStore.ttsRate, 0.5, accuracy: 0.0001)
        XCTAssertFalse(uiStore.isTTSMuted)
        XCTAssertEqual(uiStore.appearanceMode, .dark)
        XCTAssertEqual(uiStore.hudSnapCorner, .topCenter)
        XCTAssertFalse(uiStore.isEvalJSONLLoggingEnabled)

        // Verify `deviceNotEligible` exact §6.2 strings.
        uiStore.handleInlineControl(.recheckReadiness)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.deviceNotEligible)))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Model Unavailable")
        XCTAssertEqual(
            uiStore.statePresentation.inlineBannerTitle,
            "Mac Not Eligible for On-Device Model (deviceNotEligible)"
        )
        XCTAssertEqual(uiStore.statePresentation.controlLabels, ["Select Model…"])

        // 2. Settings tab navigation via inline controls.
        var openedTabs: [SettingsTabID] = []
        uiStore.onOpenSettingsTab = { openedTabs.append($0) }
        uiStore.handleInlineControl(.selectModel)
        uiStore.handleInlineControl(.signInOrUpdateKey)
        uiStore.handleInlineControl(.modelSelector)
        await uiStore.flushCommands()
        XCTAssertEqual(openedTabs, [.modelsAndAccounts, .modelsAndAccounts, .modelsAndAccounts])

        // 3. `[ Test Connection & Capabilities ]` routing.
        uiStore.testConnectionAndCapabilities(for: endpoint.id)
        await uiStore.flushCommands()
        let probedIDs = await prober.probedEndpointIDs
        XCTAssertEqual(probedIDs, [endpoint.id])
        XCTAssertEqual(uiStore.latestConnectionProbeResults[endpoint.id], expectedProbeResult)
        XCTAssertEqual(
            uiStore.ollamaLocalityStatuses[endpoint.id],
            .verifiedLocal(digest: "sha256:abc123")
        )

        // 4. Interaction, Speed, TTS, Appearance, HUD Corner, Clear Inspector, and Eval JSONL toggle routing.
        let customShortcut = KeyboardShortcutSpec(
            keyCode: 49,
            carbonModifiers: 2048,
            displayLabel: "⌥Space"
        )
        uiStore.setSummonShortcut(customShortcut)
        uiStore.setInitialInputModalityPreference(.voice)
        uiStore.setTTSPreferences(voiceID: "  com.apple.voice.compact.ja-JP.Kyoko  ", rate: 1.8, muted: true)
        uiStore.setAppearanceMode(.light)
        uiStore.setHUDSnapCorner(.topRight)
        uiStore.setEvalJSONLLoggingEnabled(true)
        await uiStore.flushCommands()

        let stopSpeakingAfterMute = await audioSpy.stopSpeakingCalls
        let evalEnableHistory1 = await evalSpy.enableHistory
        XCTAssertEqual(uiStore.summonShortcut, customShortcut)
        XCTAssertEqual(uiStore.initialInputModalityPreference, .voice)
        XCTAssertEqual(uiStore.ttsVoiceIdentifier, "com.apple.voice.compact.ja-JP.Kyoko")
        XCTAssertEqual(uiStore.ttsRate, 1.0, accuracy: 0.0001, "Out-of-range TTS rate must clamp safely to 1.0")
        XCTAssertTrue(uiStore.isTTSMuted)
        XCTAssertGreaterThanOrEqual(stopSpeakingAfterMute, 1)
        XCTAssertEqual(uiStore.appearanceMode, .light)
        XCTAssertEqual(uiStore.hudSnapCorner, .topRight)
        XCTAssertTrue(uiStore.isEvalJSONLLoggingEnabled)
        XCTAssertEqual(evalEnableHistory1, [true])

        // Select verified-local Ollama endpoint, resume via inline control, run a turn, then clear Turn Inspector & disable eval JSONL.
        uiStore.selectModel(.configuredEndpoint(endpointID: endpoint.id))
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelChanged))

        uiStore.handleInlineControl(.resume)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .idle)

        uiStore.submitUserText("テストターン")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.turnInspectorEntries.count, 1)

        uiStore.clearTurnInspector()
        uiStore.setEvalJSONLLoggingEnabled(false)
        await uiStore.flushCommands()

        let evalEnableHistory2 = await evalSpy.enableHistory
        XCTAssertTrue(uiStore.turnInspectorEntries.isEmpty)
        XCTAssertFalse(uiStore.isEvalJSONLLoggingEnabled)
        XCTAssertEqual(evalEnableHistory2, [true, false])
    }
}
