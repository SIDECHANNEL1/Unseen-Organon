import CoreGraphics
import Foundation
import os
import SkydiveAudio
@testable import SkydiveCore
@testable import SkydiveOrchestrator
import XCTest

private actor M4bInMemoryConfigStore: ProviderConfigurationStoring {
    var selection: SavedModelSelection?
    var endpoints: [EndpointConfiguration]
    init(selection: SavedModelSelection? = nil, endpoints: [EndpointConfiguration] = []) {
        self.selection = selection; self.endpoints = endpoints
    }
    func loadSavedSelection() async -> SavedModelSelection? { selection }
    func loadSavedSelectionResult() async -> PersistedSelectionLoadResult { .init(selection: selection, errorDescription: nil) }
    func saveSelection(_ selection: SavedModelSelection) async throws { self.selection = selection }
    func loadEndpoints() async -> [EndpointConfiguration] { endpoints }
    func loadEndpointsResult() async -> PersistedEndpointsLoadResult { .init(endpoints: endpoints, errorDescription: nil) }
    func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws { self.endpoints = endpoints }
}

private actor M4bSpyBackendBuilder: ModelBackendBuilding {
    var clearedOrigins: [URL] = []
    var storedKeys: [String: String] = [:]
    let makeHandler: @Sendable (SavedModelSelection, [EndpointConfiguration]) async throws -> any ModelBackend

    init(makeHandler: @escaping @Sendable (SavedModelSelection, [EndpointConfiguration]) async throws -> any ModelBackend) {
        self.makeHandler = makeHandler
    }
    func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend {
        try await makeHandler(selection, endpoints)
    }
    func makeBackendResult(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> BuiltModelBackend {
        BuiltModelBackend(backend: try await makeHandler(selection, endpoints))
    }
    func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
        if let apiKey { storedKeys[originURL.absoluteString] = apiKey }
        return .systemDataProtectionKeychain
    }
    func clearAPIKey(for originURL: URL) async throws {
        clearedOrigins.append(originURL)
        storedKeys.removeValue(forKey: originURL.absoluteString)
    }
    func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
}

private final class M4bOrderCheckingBackend: ModelBackend, Sendable {
    let id: BackendID
    let latencyClass: BackendLatencyClass = .classCOfficialCLIRuntime
    private let readiness: BackendReadiness
    private let didProbe = OSAllocatedUnfairLock<Bool>(initialState: false)
    init(id: BackendID, readiness: BackendReadiness = .ready) {
        self.id = id
        self.readiness = readiness
    }

    func probeReadiness() async -> BackendReadiness {
        didProbe.withLock { $0 = true }
        return readiness
    }
    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsStillImages: true, structuredOutput: .promptValidatedJSON, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        let resolved = didProbe.withLock { $0 }
        return ProvenanceBadge(
            brainLabel: resolved ? "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1" : "OpenCode (127.0.0.1) -> Unverified (Preflight Pending)",
            payerLabel: resolved ? "OpenCode / Upstream Account (OpenAI)" : "OpenCode / Upstream Unverified (Preflight Pending)",
            transmittedModalities: [.systemPrompt], transmitsExternally: true, activeCustomRuleCount: activeCustomRuleCount
        )
    }
    func countTokens(for payload: PromptPayload) async -> Int { 0 }
    func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func cancelActiveTurn() async {}
}

private final class M4bSpyProber: ConnectionCapabilityProbing, Sendable {
    let callCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    func probe(configuration: EndpointConfiguration, abortToken: AbortToken) async -> ConnectionProbeResult {
        callCount.withLock { $0 += 1 }
        return ConnectionProbeResult(endpointID: configuration.id, reachable: true)
    }
    func probe(configuration: EndpointConfiguration, abortToken: AbortToken, allowVertexADCCredentialRead: Bool) async -> ConnectionProbeResult {
        callCount.withLock { $0 += 1 }
        return ConnectionProbeResult(endpointID: configuration.id, reachable: allowVertexADCCredentialRead)
    }
}

private actor M4bNoopPerception: PerceptionCapturing {
    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        ObservationSnapshot(epoch: epoch, capturedAtContinuousTicks: MonotonicTime.nowTicks(), frontmostPID: 1, frontmostBundleID: "app.test", frontmostAppName: "Test", windowID: 1, windowTitle: "Win", isPartialSnapshot: false, candidates: [])
    }
}

private actor M4bNoopMotor: MotorExecuting {
    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        .aborted(nil)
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

private struct M4bGrantedPermissions: PermissionChecking {
    func isGranted(_ kind: PermissionKind) -> Bool { true }
    func hasAudioInputDevice() -> Bool { true }
    func openSystemSettings(for target: SettingsNavigationTarget) {}
    func microphoneAuthorizationState() -> MicrophoneAuthorizationState { .authorized }
}

final class M4bSwitchAndCoordinatorWiringTests: XCTestCase {
    func testVertexURLClearNeverDeletesSharedKeychainKeyAndProvenanceRunsAfterPreflight() async throws {
        let sharedURL = "https://us-central1-aiplatform.googleapis.com"
        let custom = EndpointConfiguration(displayName: "Custom Shared", preset: .openAICompatibleCustom, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "m1")
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let openCode = EndpointConfiguration(displayName: "OpenCode", preset: .openCodeCLI, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gpt-4.1")

        let store = M4bInMemoryConfigStore(endpoints: [custom, vertex, openCode])
        let builder = M4bSpyBackendBuilder { sel, eps in
            if sel == .configuredEndpoint(endpointID: openCode.id) {
                return M4bOrderCheckingBackend(id: .openCode(endpointID: openCode.id))
            }
            return FailClosedUnavailableModelBackend(selection: sel, endpoint: nil, failure: ProviderError.modelUnavailable(.modelNotReady))
        }
        let readiness = SystemReadinessController(permissionChecker: M4bGrantedPermissions())
        let controller = ModelSwitchController(configurationStore: store, backendBuilder: builder)

        // R1 P1-4: Clearing Vertex explicit baseURLString MUST NOT delete Keychain key on shared origin
        _ = try await builder.storeAPIKey("sk-shared-keep", for: URL(string: sharedURL)!)
        _ = await controller.loadPersistedEndpointsSnapshot(readinessController: readiness)
        var clearedVertex = vertex; clearedVertex.baseURLString = ""
        _ = await controller.upsertEndpointConfiguration(clearedVertex, apiKey: nil, readinessController: readiness)
        let cleared = await builder.clearedOrigins
        XCTAssertTrue(cleared.isEmpty, "Vertex URL edit must never trigger Keychain clearAPIKey")

        // R1 P2-4: ModelSwitchController calls provenance AFTER probeReadiness()
        let resolution = await controller.selectModel(
            .configuredEndpoint(endpointID: openCode.id),
            activeCustomRuleCount: 0,
            readinessController: readiness
        )
        XCTAssertEqual(resolution.provenanceBadge.brainLabel, "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1")
    }

    @MainActor
    func testPausedSpeedEditTransitionsToModelChangedAndUnselectedVertexProbeIsBlocked() async {
        let anthropic = EndpointConfiguration(displayName: "Claude", preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", apiStyle: .chatCompletions, modelIdentifier: "claude-sonnet-4-6", modelSpeedTier: .standard)
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let store = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: anthropic.id), endpoints: [anthropic, vertex])
        let builder = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: anthropic.id) {
                return M4bOrderCheckingBackend(id: .anthropicAPI(endpointID: anthropic.id), readiness: .unavailable(.modelNotReady))
            }
            return M4bOrderCheckingBackend(id: .geminiVertex(endpointID: vertex.id))
        }
        let prober = M4bSpyProber()
        let coordinator = SessionCoordinator(
            configurationStore: store,
            backendBuilder: builder,
            perception: M4bNoopPerception(),
            motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(),
            capabilityProber: prober
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        uiStore.handleInlineControl(.recheckReadiness)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.modelNotReady)))

        // R1 P1-3: Unselected Vertex row fails closed without touching capabilityProber
        uiStore.testConnectionAndCapabilities(for: vertex.id)
        await uiStore.flushCommands()
        XCTAssertEqual(prober.callCount.withLock { $0 }, 0)
        let vProbe = uiStore.latestConnectionProbeResults[vertex.id]
        XCTAssertEqual(vProbe?.reachable, false)

        // R1 P2-3: From paused state, edit ONLY modelSpeedTier -> transitions to .paused(.modelChanged)
        var faster = anthropic; faster.modelSpeedTier = .fastest
        uiStore.upsertEndpointConfiguration(faster, apiKey: nil)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == anthropic.id })?.modelSpeedTier, .fastest)
        XCTAssertEqual(uiStore.sessionState, .paused(.modelChanged))
    }

    @MainActor
    func testMidProbeVertexDeselectionAbortsAndCommitsNothing() async {
        let vertex = EndpointConfiguration(displayName: "Vertex A", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let store = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder = M4bSpyBackendBuilder { _, _ in M4bOrderCheckingBackend(id: .geminiVertex(endpointID: vertex.id)) }
        let suspendingProber = M4bSuspendingVertexProber()
        let coordinator = SessionCoordinator(
            configurationStore: store, backendBuilder: builder,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(), capabilityProber: suspendingProber
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        let probeTask = Task { await coordinator.testConnectionAndCapabilities(for: vertex.id) }
        await suspendingProber.waitUntilEntered()
        // Deselect while .idle: must synchronously abort the in-flight Vertex probe token
        await coordinator.selectModel(.appleFoundationModels)
        let abortedMidProbe = await suspendingProber.isLatestTokenAborted()
        XCTAssertTrue(abortedMidProbe, "Switching away from Vertex while idle must abort its in-flight probe token")
        await suspendingProber.release()
        await probeTask.value
        await uiStore.flushCommands()
        XCTAssertNil(uiStore.latestConnectionProbeResults[vertex.id])
    }

    func testVertexNeverBlocksDestinationKeyClearAndSameOriginPresetSwitchOrphansKey() async throws {
        let sharedURL = "https://us-central1-aiplatform.googleapis.com"
        let customID = UUID()
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let customOther = EndpointConfiguration(id: customID, displayName: "Custom Other", preset: .openAICompatibleCustom, baseURLString: "https://other.example.test/v1", apiStyle: .chatCompletions, modelIdentifier: "m1")
        let store = M4bInMemoryConfigStore(endpoints: [vertex, customOther])
        let builder = M4bSpyBackendBuilder { sel, _ in
            FailClosedUnavailableModelBackend(selection: sel, endpoint: nil, failure: ProviderError.modelUnavailable(.modelNotReady))
        }
        let readiness = SystemReadinessController(permissionChecker: M4bGrantedPermissions())
        let controller = ModelSwitchController(configurationStore: store, backendBuilder: builder)
        _ = try await builder.storeAPIKey("sk-dest-only-vertex", for: URL(string: sharedURL)!)
        _ = await controller.loadPersistedEndpointsSnapshot(readinessController: readiness)

        // 1. Moving custom endpoint to an origin occupied ONLY by Vertex with apiKey "" MUST still clear that origin (R2 P1-2)
        var moved = customOther; moved.baseURLString = sharedURL
        _ = await controller.upsertEndpointConfiguration(moved, apiKey: "", readinessController: readiness)
        let clearedAfterMove = await builder.clearedOrigins
        XCTAssertTrue(clearedAfterMove.contains(URL(string: sharedURL)!), "Vertex must not block Keychain clear on destination origin")

        // 2. Converting an API-key preset to Vertex on the SAME origin MUST orphan and clear its Keychain key (R2 P1-2)
        _ = try await builder.storeAPIKey("sk-same-origin-convert", for: URL(string: sharedURL)!)
        let clearedCountBefore = clearedAfterMove.count
        let converted = EndpointConfiguration(id: customID, displayName: "Converted Vertex", preset: .geminiVertexADC, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        _ = await controller.upsertEndpointConfiguration(converted, apiKey: nil, readinessController: readiness)
        let clearedAfterConvert = await builder.clearedOrigins
        XCTAssertGreaterThan(clearedAfterConvert.count, clearedCountBefore)
        XCTAssertEqual(clearedAfterConvert.last.flatMap { CanonicalOrigin(url: $0) }, CanonicalOrigin(urlString: sharedURL))
    }

    @MainActor
    func testActiveOpenCodeProbeDoesNotOverwriteLiveProvenanceAndUIStoreOptimisticallyResetsAck() async {
        let openCode = EndpointConfiguration(displayName: "OpenCode", preset: .openCodeCLI, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gpt-4.1", externalRouteAcknowledged: true)
        let anthropic = EndpointConfiguration(displayName: "Claude", preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", apiStyle: .chatCompletions, modelIdentifier: "claude-sonnet-4-6", externalRouteAcknowledged: true, modelSpeedTier: .standard)
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", externalRouteAcknowledged: true, vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let store = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: openCode.id), endpoints: [openCode, anthropic, vertex])
        let builder = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: openCode.id) { return M4bOrderCheckingBackend(id: .openCode(endpointID: openCode.id)) }
            return M4bOrderCheckingBackend(id: .anthropicAPI(endpointID: anthropic.id))
        }
        let coordinator = SessionCoordinator(
            configurationStore: store, backendBuilder: builder,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(), capabilityProber: M4bDifferentOpenCodeProber()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()
        let liveBefore = uiStore.provenanceBadge.brainLabel
        uiStore.testConnectionAndCapabilities(for: openCode.id)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.provenanceBadge.brainLabel, liveBefore)
        XCTAssertFalse(uiStore.provenanceBadge.brainLabel.contains("OtherProvider"))

        // R2 P3-3: Optimistic UIStore upsert immediately clears externalRouteAcknowledged before flushCommands()
        var speedEdit = anthropic; speedEdit.modelSpeedTier = .fastest
        uiStore.upsertEndpointConfiguration(speedEdit, apiKey: nil)
        XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == anthropic.id })?.externalRouteAcknowledged, false)
        var locEdit = vertex; locEdit.vertexLocation = "global"
        uiStore.upsertEndpointConfiguration(locEdit, apiKey: nil)
        XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == vertex.id })?.externalRouteAcknowledged, false)
        var ocEdit = openCode; ocEdit.openCodeProviderID = "anthropic"
        uiStore.upsertEndpointConfiguration(ocEdit, apiKey: nil)
        XCTAssertEqual(uiStore.endpointConfigurations.first(where: { $0.id == openCode.id })?.externalRouteAcknowledged, false)
    }

    @MainActor
    func testUIQueueDeselectionAbortsVertexProbeWithoutWaitingForCompletionAndClearsStaleOnSameUUIDEdit() async {
        let vertex = EndpointConfiguration(displayName: "Vertex A", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let store = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder = M4bSpyBackendBuilder { _, _ in M4bOrderCheckingBackend(id: .geminiVertex(endpointID: vertex.id)) }
        let suspendingProber = M4bSuspendingVertexProber()
        let coordinator = SessionCoordinator(
            configurationStore: store, backendBuilder: builder,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(), capabilityProber: suspendingProber
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        // R3 #1: Start probe through SessionUIStore, then deselect through SessionUIStore while probe is blocked
        uiStore.testConnectionAndCapabilities(for: vertex.id)
        await suspendingProber.waitUntilEntered()
        uiStore.selectModel(.appleFoundationModels)
        let abortedSync = await suspendingProber.isLatestTokenAborted()
        XCTAssertTrue(abortedSync, "UI selectModel must synchronously abort in-flight Vertex probe")
        // Verify coordinator actually switches to Apple FM BEFORE releasing the suspended probe
        var switchedWhileBlocked = false
        for _ in 0..<50 {
            if await coordinator.currentSavedModelSelection() == .appleFoundationModels { switchedWhileBlocked = true; break }
            await Task.yield()
        }
        XCTAssertTrue(switchedWhileBlocked, "UI queue must not block selectModel behind in-flight probe")
        await suspendingProber.release()
        await uiStore.flushCommands()
        XCTAssertNil(uiStore.latestConnectionProbeResults[vertex.id])

        // Rapid queued deselection before commandDrainTask drains must fail closed without a reachable Vertex probe result
        uiStore.selectModel(.configuredEndpoint(endpointID: vertex.id))
        uiStore.testConnectionAndCapabilities(for: vertex.id)
        uiStore.selectModel(.appleFoundationModels)
        await uiStore.flushCommands()
        let rapidProbe = uiStore.latestConnectionProbeResults[vertex.id]
        XCTAssertTrue(rapidProbe == nil || (rapidProbe?.reachable == false && rapidProbe?.errorDescription?.contains("unselected") == true))

        // R3 #7: Same-UUID optimistic edit immediately strips cached probe & stale disclosure before flushCommands()
        uiStore.latestConnectionProbeResults[vertex.id] = ConnectionProbeResult(endpointID: vertex.id, reachable: true)
        uiStore.provenanceBadge = ProvenanceBadge(
            brainLabel: "Vertex AI (proj-1/us-central1)", payerLabel: "GCP Billing (proj-1)",
            transmittedModalities: [.systemPrompt], transmitsExternally: true,
            vertexADCDisclosure: VertexADCStatusSummary(projectID: "proj-1", location: "us-central1", credentialType: "authorized_user", billingProjectNotice: "GCP Billing (proj-1)", credentialSourceLabel: "adc"),
            sourceEndpointID: vertex.id
        )
        var editedVertex = vertex; editedVertex.vertexLocation = "europe-west1"
        uiStore.upsertEndpointConfiguration(editedVertex, apiKey: nil)
        XCTAssertNil(uiStore.latestConnectionProbeResults[vertex.id])
        XCTAssertNil(uiStore.provenanceBadge.sourceEndpointID)
        XCTAssertNil(uiStore.provenanceBadge.vertexADCDisclosure)
    }

    func testRefreshReadinessDeselectionSkipsVertexProbeAndPreLoadVertexNeverGrantsClearOrBumpsKeyRev() async throws {
        let sharedURL = "https://us-central1-aiplatform.googleapis.com"
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let ollama = EndpointConfiguration(displayName: "Ollama", preset: .ollama, baseURLString: "http://127.0.0.1:11434/v1", apiStyle: .chatCompletions, modelIdentifier: "llama3")
        let vSpy = M4bProbeCountingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let suspendingOllama = M4bSuspendingOllamaClassifier()
        let store = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex, ollama])
        let builder = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return vSpy }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let coordinator = SessionCoordinator(
            configurationStore: store, backendBuilder: builder,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(), ollamaClassifier: suspendingOllama
        )
        // R3 #2: Deselect Vertex while refreshSystemReadiness is suspended classifying Ollama -> Vertex probeReadiness never runs
        _ = await coordinator.refreshSystemReadiness()
        await vSpy.resetProbeCalls()
        await suspendingOllama.armSuspendNextCall()
        let refreshTask = Task { await coordinator.refreshSystemReadiness() }
        await suspendingOllama.waitUntilEntered()
        await coordinator.selectModel(.appleFoundationModels)
        await suspendingOllama.release()
        _ = await refreshTask.value
        let vProbeCalls = await vSpy.probeCalls
        XCTAssertEqual(vProbeCalls, 0, "Deselected Vertex backend must not be probed after readiness await")

        // R3 #3 & #8: On-disk Vertex sharing origin O with another API-key endpoint never grants deferred clear or gets key-rev bump
        let targetID = UUID()
        let diskVertex = EndpointConfiguration(id: targetID, displayName: "Disk Vertex", preset: .geminiVertexADC, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let otherAPI = EndpointConfiguration(displayName: "Other Key", preset: .openAICompatibleCustom, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "m1")
        let gateStore = M4bFlakyLoadConfigStore(endpoints: [diskVertex, otherAPI])
        let keyBuilder = M4bSpyBackendBuilder { sel, _ in
            FailClosedUnavailableModelBackend(selection: sel, endpoint: nil, failure: ProviderError.modelUnavailable(.modelNotReady))
        }
        _ = try await keyBuilder.storeAPIKey("sk-shared-keep", for: URL(string: sharedURL)!)
        let readiness = SystemReadinessController(permissionChecker: M4bGrantedPermissions())
        let msc = ModelSwitchController(configurationStore: gateStore, backendBuilder: keyBuilder)
        // Put sameIDAPI in memory (seq 2), then enqueue empty-key .deferredKeyOperation (seq 1) while disk load temporarily fails (on-disk record is Vertex!)
        let sameIDAPI = EndpointConfiguration(id: targetID, displayName: "Now API", preset: .openAICompatibleCustom, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "m2")
        _ = await msc.upsertEndpointConfiguration(sameIDAPI, apiKey: nil, readinessController: readiness, operationSequence: 2)
        _ = await msc.upsertEndpointConfiguration(sameIDAPI, apiKey: "", readinessController: readiness, operationSequence: 1)
        await gateStore.setShouldFailLoad(false)
        _ = await msc.loadPersistedEndpointsSnapshot(readinessController: readiness)
        let clearedOrigins = await keyBuilder.clearedOrigins
        XCTAssertTrue(clearedOrigins.isEmpty, "On-disk Vertex must never grant allowClearWhenShared for a deferred key clear")

        // R3 #8: Pre-load key mutation on O must not bump revision for a Vertex endpoint loaded on O
        let pureVertex = EndpointConfiguration(displayName: "Pure Vertex", preset: .geminiVertexADC, baseURLString: sharedURL, apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let gateStore2 = M4bFlakyLoadConfigStore(endpoints: [pureVertex, otherAPI])
        let msc2 = ModelSwitchController(configurationStore: gateStore2, backendBuilder: keyBuilder)
        _ = await msc2.upsertEndpointConfiguration(otherAPI, apiKey: "sk-new-preload", readinessController: readiness)
        await gateStore2.setShouldFailLoad(false)
        let snap2 = await msc2.loadPersistedEndpointsSnapshot(readinessController: readiness)
        XCTAssertEqual(snap2.endpointKeyRevisions[pureVertex.id, default: 0], 0, "Pre-load key notification must not bump Vertex key revision")
    }

    @MainActor
    func testHugeRetryAfterDoesNotTrapAndFirstTurnVertexRefreshesOAuthScopes() async {
        // R3 #4: Huge finite Retry-After in coordinator and FailClosedUnavailableModelBackend
        let hugeErr = ProviderError.quotaOrRateLimited(retryAfterSeconds: Double.greatestFiniteMagnitude)
        let failBackend = FailClosedUnavailableModelBackend(selection: .appleFoundationModels, endpoint: nil, failure: hugeErr)
        let failReadiness = await failBackend.probeReadiness()
        XCTAssertEqual(failReadiness, .quotaOrRateLimited(retryAfterSeconds: Int(Int32.max)))

        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let vScopeBackend = M4bScopeUpdatingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let store = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder = M4bSpyBackendBuilder { _, _ in vScopeBackend }
        let coordinator = SessionCoordinator(
            configurationStore: store, backendBuilder: builder,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        // R3 #6: First-turn Vertex decide updates OAuth scopes in active provenanceBadge immediately
        uiStore.submitUserText("hi")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.provenanceBadge.vertexADCDisclosure?.resolvedScopes, ["https://www.googleapis.com/auth/cloud-platform"])

        // R3 #4: Huge finite Retry-After in coordinator does not trap
        await coordinator.handleQuotaOrRateLimited(retryAfterSeconds: Double.greatestFiniteMagnitude)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .paused(.quotaOrRateLimited))
        XCTAssertTrue(uiStore.lastQuotaOrLimitNotice?.contains("\(Int(Int32.max))s") == true)
    }

    @MainActor
    func testR5VertexSelectionAbortRegistryClosesEditReadinessDecideRaceStopAndErrorScopeRefresh() async {
        // 1. P1-1: Upserting active Vertex suspended in Ollama classification -> UI deselects -> Vertex probeReadiness never runs
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let ollama = EndpointConfiguration(displayName: "Ollama", preset: .ollama, baseURLString: "http://127.0.0.1:11434/v1", apiStyle: .chatCompletions, modelIdentifier: "llama3")
        let vSpy1 = M4bProbeCountingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let suspendingOllama = M4bSuspendingOllamaClassifier()
        let store1 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex, ollama])
        let builder1 = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return vSpy1 }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let coordinator1 = SessionCoordinator(
            configurationStore: store1, backendBuilder: builder1,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(), ollamaClassifier: suspendingOllama
        )
        let uiStore1 = SessionUIStore(coordinator: coordinator1)
        await uiStore1.flushCommands()
        await vSpy1.resetProbeCalls()
        await suspendingOllama.armSuspendNextCall()
        var editedVertex = vertex; editedVertex.modelIdentifier = "gemini-2.5-pro"
        let upsertTask = Task {
            await coordinator1.upsertEndpointConfiguration(editedVertex, apiKey: nil)
        }
        await suspendingOllama.waitUntilEntered()
        uiStore1.selectModel(.appleFoundationModels)
        await suspendingOllama.release()
        await upsertTask.value
        await uiStore1.flushCommands()
        let p1ProbeCalls = await vSpy1.probeCalls
        XCTAssertEqual(p1ProbeCalls, 0, "P1-1: Vertex readiness invoked from upsertEndpointConfiguration must abort after UI deselection")

        // 2. P1-2: Live Vertex decide suspended -> UI selectModel(.appleFoundationModels) synchronously aborts decide's abortToken
        let suspendingDecide = M4bSuspendingVertexDecideBackend(id: .geminiVertex(endpointID: vertex.id))
        let store2 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder2 = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return suspendingDecide }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let coordinator2 = SessionCoordinator(
            configurationStore: store2, backendBuilder: builder2,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions()
        )
        let uiStore2 = SessionUIStore(coordinator: coordinator2)
        await uiStore2.flushCommands()
        uiStore2.submitUserText("run")
        await suspendingDecide.waitUntilEntered()
        uiStore2.selectModel(.appleFoundationModels)
        let decideAbortedSync = await suspendingDecide.isLatestTokenAborted()
        XCTAssertTrue(decideAbortedSync, "P1-2: UI deselection must synchronously abort live Vertex decide token")
        await suspendingDecide.release()
        await uiStore2.flushCommands()
        XCTAssertEqual(uiStore2.savedModelSelection, .appleFoundationModels)
        XCTAssertNotEqual(uiStore2.sessionState, .paused(.networkError))

        // 3. P2-1: Aborted Vertex probe returning before queued selectModel commits must NOT commit into latestConnectionProbeResults
        let ignoringProber = M4bSuspendingVertexProber()
        let vSpy3 = M4bProbeCountingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let store3 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder3 = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return vSpy3 }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let coordinator3 = SessionCoordinator(
            configurationStore: store3, backendBuilder: builder3,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(), capabilityProber: ignoringProber
        )
        let uiStore3 = SessionUIStore(coordinator: coordinator3)
        await uiStore3.flushCommands()
        let probeTask3 = Task { await coordinator3.testConnectionAndCapabilities(for: vertex.id) }
        await ignoringProber.waitUntilEntered()
        _ = coordinator3.noteUIDesiredSelectionAndCancelVertexProbesSynchronously(.appleFoundationModels, stopGeneration: 0)
        await ignoringProber.release()
        await probeTask3.value
        let committedAfterAbort = await coordinator3.projection().latestConnectionProbeResults[vertex.id]
        XCTAssertNil(committedAfterAbort, "P2-1: Aborted Vertex probe must not commit even before queued selectModel executes")

        // 4. P2-2: uiStore.selectModel(.appleFM) + uiStore.stopSession() discards queued UI intent so Vertex stays unblocked; setModelBackend syncs registry
        let vSpy4 = M4bProbeCountingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let store4 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder4 = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return vSpy4 }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let coordinator4 = SessionCoordinator(
            configurationStore: store4, backendBuilder: builder4,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions(), capabilityProber: M4bSpyProber()
        )
        let uiStore4 = SessionUIStore(coordinator: coordinator4)
        await uiStore4.flushCommands()
        await vSpy4.resetProbeCalls()
        uiStore4.selectModel(.appleFoundationModels)
        uiStore4.stopSession()
        await uiStore4.flushCommands()
        let persistedAfterStop = await coordinator4.currentSavedModelSelection()
        XCTAssertEqual(persistedAfterStop, .configuredEndpoint(endpointID: vertex.id))
        _ = await coordinator4.refreshSystemReadiness()
        let callsAfterDiscardedStop = await vSpy4.probeCalls
        XCTAssertGreaterThan(callsAfterDiscardedStop, 0, "P2-2: Stop-discarded UI deselection must not keep blocking Vertex readiness")

        await coordinator4.setModelBackend(M4bOrderCheckingBackend(id: .appleFoundationModels))
        await vSpy4.resetProbeCalls()
        await coordinator4.testConnectionAndCapabilities(for: vertex.id)
        let probeAfterSetBackend = await coordinator4.projection().latestConnectionProbeResults[vertex.id]
        XCTAssertEqual(probeAfterSetBackend?.reachable, false)

        // 5. P2-3: First Vertex decide resolves OAuth scopes then throws quotaOrRateLimited -> provenanceBadge still refreshes scopes
        let throwingVertex = M4bScopeUpdatingVertexBackend(
            id: .geminiVertex(endpointID: vertex.id),
            errorAfterResolvingScopes: .quotaOrRateLimited(retryAfterSeconds: 10)
        )
        let store5 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder5 = M4bSpyBackendBuilder { _, _ in throwingVertex }
        let coordinator5 = SessionCoordinator(
            configurationStore: store5, backendBuilder: builder5,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions()
        )
        let uiStore5 = SessionUIStore(coordinator: coordinator5)
        await uiStore5.flushCommands()
        uiStore5.submitUserText("hi")
        await uiStore5.flushCommands()
        XCTAssertEqual(uiStore5.sessionState, .paused(.quotaOrRateLimited))
        XCTAssertEqual(
            uiStore5.provenanceBadge.vertexADCDisclosure?.resolvedScopes,
            ["https://www.googleapis.com/auth/cloud-platform"],
            "P2-3: Post-OAuth error path must still refresh Vertex provenanceBadge scopes"
        )
    }

    @MainActor
    func testR6PostDecideProvenanceAbortExternalStopIntentCleanupAndParentCallbackRelease() async {
        // 1. R5 P1: UI deselection during post-decide provenance() MUST prevent stale action from reaching motor
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let postProvBackend = M4bPostDecideProvenanceSuspendingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let motor1 = M4bRecordingMotor()
        let store1 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder1 = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return postProvBackend }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let coordinator1 = SessionCoordinator(
            configurationStore: store1, backendBuilder: builder1,
            perception: M4bButtonPerception(), motorExecutor: motor1,
            permissionChecker: M4bGrantedPermissions()
        )
        let uiStore1 = SessionUIStore(coordinator: coordinator1)
        await uiStore1.flushCommands()
        await postProvBackend.armSuspendAfterDecide()
        uiStore1.submitUserText("click")
        await postProvBackend.waitUntilProvenanceEntered()
        uiStore1.selectModel(.appleFoundationModels)
        await postProvBackend.releaseProvenance()
        await uiStore1.flushCommands()
        let motorCalls = await motor1.executeCalls
        XCTAssertEqual(motorCalls, 0, "R5 P1: Deselection during post-decide provenance() must block motor execution")
        XCTAssertEqual(uiStore1.savedModelSelection, .appleFoundationModels)

        // 2. R5 P2-1: External hard-stop discarding queued UI selectModel before coordinator invocation must release uiDesiredSelectionSeq
        let vSpy2 = M4bProbeCountingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let store2 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder2 = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return vSpy2 }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let abortCtrl = LocalAbortEpochController()
        let coordinator2 = SessionCoordinator(
            configurationStore: store2, backendBuilder: builder2,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            abortController: abortCtrl,
            permissionChecker: M4bGrantedPermissions()
        )
        let uiStore2 = SessionUIStore(coordinator: coordinator2)
        await uiStore2.flushCommands()
        await vSpy2.resetProbeCalls()
        uiStore2.onBeforeCommandPreExecRecheckForTesting = {
            _ = abortCtrl.triggerExplicitStop(branch: .escDoublePress)
        }
        uiStore2.selectModel(.appleFoundationModels)
        await uiStore2.flushCommands()
        let keptVertex = await coordinator2.currentSavedModelSelection()
        XCTAssertEqual(keptVertex, .configuredEndpoint(endpointID: vertex.id))
        _ = await coordinator2.refreshSystemReadiness()
        let callsAfterExternalStop = await vSpy2.probeCalls
        XCTAssertGreaterThan(callsAfterExternalStop, 0, "R5 P2-1: External hard-stop discarded selectModel must release pending UI intent")

        // 3. R5 P2-2: Released child tokens must unregister callbacks from parent AbortEpochSource
        let parentSource = AbortEpochSource()
        let parentToken = parentSource.issueToken(isSessionActing: false)
        let registry = VertexSelectionAbortRegistry()
        let vID = UUID()
        for _ in 0..<50 {
            let reg = registry.acquireToken(for: vID, parentToken: parentToken)
            registry.releaseToken(for: vID, runID: reg.runID)
        }
        XCTAssertEqual(parentSource.registeredCallbackCountForTesting, 0, "R5 P2-2: Released child tokens must not accumulate on parent AbortEpochSource")
        let liveReg = registry.acquireToken(for: vID, parentToken: parentToken)
        XCTAssertEqual(parentSource.registeredCallbackCountForTesting, 0, "R7 P1: Composite token reads primary epoch directly without registering parent callback")
        parentSource.bumpEpoch()
        XCTAssertTrue(liveReg.token.isAborted, "R5 P2-2: Live child token must still abort when parent epoch bumps")
        XCTAssertEqual(parentSource.registeredCallbackCountForTesting, 0)
        registry.releaseToken(for: vID, runID: liveReg.runID)
    }

    @MainActor
    func testR7ActPhaseDeselectionBlocksMotorAndCatchProvenanceStopPreservesStoppedState() async {
        // 1. R6 P1: Deselection during pre-action screen capture (after decide & provenance already returned) MUST block motor
        let vertex = EndpointConfiguration(displayName: "Vertex", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let actBackend = M4bPostDecideProvenanceSuspendingVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let screenCap = M4bSuspendingScreenCapturer()
        let motor1 = M4bRecordingMotor()
        let store1 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder1 = M4bSpyBackendBuilder { sel, _ in
            if sel == .configuredEndpoint(endpointID: vertex.id) { return actBackend }
            return M4bOrderCheckingBackend(id: .appleFoundationModels)
        }
        let coordinator1 = SessionCoordinator(
            perception: M4bButtonPerception(),
            backend: actBackend,
            motorExecutor: motor1,
            permissionChecker: M4bGrantedPermissions(),
            configurationStore: store1,
            backendBuilder: builder1,
            screenCapturer: screenCap,
            postActionVerifier: M4bNoopPostActionVerifier()
        )
        let uiStore1 = SessionUIStore(coordinator: coordinator1)
        await uiStore1.flushCommands()
        uiStore1.submitUserText("Click Confirm")
        await screenCap.waitUntilLumaEntered()
        uiStore1.selectModel(.appleFoundationModels)
        await screenCap.releaseLuma()
        await uiStore1.flushCommands()
        let motorCalls = await motor1.executeCalls
        XCTAssertEqual(motorCalls, 0, "R6 P1: Deselection during pre-action capture must block motor execution")
        XCTAssertEqual(uiStore1.savedModelSelection, .appleFoundationModels)

        // 2. R6 P2-1: Stop completing during catch-block provenance() await must preserve .stopped (never overwrite with .paused(.networkError))
        let errBackend = M4bErrorThenSuspendingProvenanceVertexBackend(id: .geminiVertex(endpointID: vertex.id))
        let store2 = M4bInMemoryConfigStore(selection: .configuredEndpoint(endpointID: vertex.id), endpoints: [vertex])
        let builder2 = M4bSpyBackendBuilder { _, _ in errBackend }
        let coordinator2 = SessionCoordinator(
            configurationStore: store2, backendBuilder: builder2,
            perception: M4bNoopPerception(), motorExecutor: M4bNoopMotor(),
            permissionChecker: M4bGrantedPermissions()
        )
        let uiStore2 = SessionUIStore(coordinator: coordinator2)
        await uiStore2.flushCommands()
        await errBackend.armSuspendAfterError()
        uiStore2.submitUserText("fail")
        await errBackend.waitUntilProvenanceEntered()
        await coordinator2.stopSession()
        await errBackend.releaseProvenance()
        await uiStore2.flushCommands()
        let finalState = await coordinator2.projection().sessionState
        XCTAssertEqual(finalState, .stopped, "R6 P2-1: Non-ProviderError catch after Stop must not overwrite .stopped with .paused(.networkError)")
    }

    func testR8CompositeAbortTokenReadsPrimaryEpochWithoutCallbackLagAndFiresOnce() {
        let primarySource = AbortEpochSource()
        let primaryToken = primarySource.issueToken(isSessionActing: true)
        let registry = VertexSelectionAbortRegistry()
        let vID = UUID()

        // 1. Primary epoch bump without invoking callbacks immediately invalidates composite token
        let reg1 = registry.acquireToken(for: vID, parentToken: primaryToken, isSessionActing: true)
        XCTAssertEqual(primarySource.registeredCallbackCountForTesting, 0)
        XCTAssertEqual(reg1.token.epoch, primaryToken.epoch)
        XCTAssertTrue(reg1.token.isSessionActing)
        let deferred = primarySource.bumpEpochDeferringCallbacks()
        XCTAssertTrue(reg1.token.isAborted, "R7 P1: Composite token must see primary epoch bump before callbacks run")
        XCTAssertTrue(reg1.token.isPrimaryAborted)
        deferred.invokeCallbacks()
        registry.releaseToken(for: vID, runID: reg1.runID)

        // 2. Secondary-only bump marks isAborted=true while preserving isPrimaryAborted=false
        let livePrimary = primarySource.issueToken(isSessionActing: true)
        let reg2 = registry.acquireToken(for: vID, parentToken: livePrimary, isSessionActing: true)
        let fireCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cancelObs = reg2.token.onAbortCancellable {
            fireCount.withLock { $0 += 1 }
        }
        registry.cancelEndpoint(vID)
        XCTAssertTrue(reg2.token.isAborted)
        XCTAssertFalse(reg2.token.isPrimaryAborted)
        XCTAssertEqual(fireCount.withLock { $0 }, 1)
        primarySource.bumpEpoch()
        XCTAssertEqual(fireCount.withLock { $0 }, 1, "Composite abort callback must fire at most once")
        cancelObs()
        XCTAssertEqual(primarySource.registeredCallbackCountForTesting, 0)
        registry.releaseToken(for: vID, runID: reg2.runID)

        // 3. Explicit unregister clears callbacks from both primary and secondary sources
        let p3 = primarySource.issueToken(isSessionActing: false)
        let reg3 = registry.acquireToken(for: vID, parentToken: p3)
        let cancel3 = reg3.token.onAbortCancellable {}
        XCTAssertEqual(primarySource.registeredCallbackCountForTesting, 1)
        cancel3()
        XCTAssertEqual(primarySource.registeredCallbackCountForTesting, 0)
        registry.releaseToken(for: vID, runID: reg3.runID)
    }
}

private actor M4bSuspendingVertexProber: ConnectionCapabilityProbing {
    private var latestToken: AbortToken?
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var didEnter = false

    func waitUntilEntered() async {
        if didEnter { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func isLatestTokenAborted() -> Bool { latestToken?.isAborted == true }
    func release() {
        let waiters = releaseWaiters; releaseWaiters.removeAll()
        for w in waiters { w.resume() }
    }
    func probe(configuration: EndpointConfiguration, abortToken: AbortToken) async -> ConnectionProbeResult {
        await probe(configuration: configuration, abortToken: abortToken, allowVertexADCCredentialRead: false)
    }
    func probe(configuration: EndpointConfiguration, abortToken: AbortToken, allowVertexADCCredentialRead: Bool) async -> ConnectionProbeResult {
        latestToken = abortToken; didEnter = true
        let waiters = enteredWaiters; enteredWaiters.removeAll()
        for w in waiters { w.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
        return ConnectionProbeResult(endpointID: configuration.id, reachable: true)
    }
}

private final class M4bDifferentOpenCodeProber: ConnectionCapabilityProbing, Sendable {
    func probe(configuration: EndpointConfiguration, abortToken: AbortToken) async -> ConnectionProbeResult {
        ConnectionProbeResult(
            endpointID: configuration.id, reachable: true,
            resolvedProvenanceBadge: ProvenanceBadge(
                brainLabel: "OpenCode (127.0.0.1) -> OtherProvider/other-model",
                payerLabel: "OpenCode / Upstream Account (OtherProvider)",
                transmittedModalities: [.systemPrompt], transmitsExternally: true,
                sourceEndpointID: configuration.id
            )
        )
    }
}

private actor M4bProbeCountingVertexBackend: ModelBackend, AbortAwareReadinessProbing {
    nonisolated let id: BackendID
    nonisolated let latencyClass: BackendLatencyClass = .classADirectAPI
    private(set) var probeCalls: Int = 0
    init(id: BackendID) { self.id = id }
    func resetProbeCalls() { probeCalls = 0 }
    func probeReadiness() async -> BackendReadiness { probeCalls += 1; return .ready }
    func probeReadiness(abortToken: AbortToken) async -> BackendReadiness {
        if abortToken.isAborted || Task.isCancelled { return .networkError("Readiness probe cancelled.") }
        probeCalls += 1; return .ready
    }
    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsStillImages: true, structuredOutput: .jsonSchema, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        ProvenanceBadge(brainLabel: "Vertex AI (proj-1/us-central1)", payerLabel: "GCP Billing (proj-1)", transmittedModalities: [.systemPrompt], transmitsExternally: true, sourceEndpointID: id.configuredEndpointID)
    }
    func countTokens(for payload: PromptPayload) async -> Int { 0 }
    nonisolated func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func cancelActiveTurn() async {}
}

private actor M4bSuspendingOllamaClassifier: OllamaLocalityClassifying {
    private var armed = false
    private var didEnter = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func armSuspendNextCall() { armed = true; didEnter = false }
    func waitUntilEntered() async {
        if didEnter { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func release() {
        let w = releaseWaiters; releaseWaiters.removeAll(); w.forEach { $0.resume() }
    }
    func classify(baseURL: URL, modelTag: String) async -> OllamaLocalityStatus {
        guard armed else { return .verifiedLocal(digest: "sha256:test") }
        armed = false
        didEnter = true
        let w = enteredWaiters; enteredWaiters.removeAll(); w.forEach { $0.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
        return .verifiedLocal(digest: "sha256:test")
    }
}

private actor M4bFlakyLoadConfigStore: ProviderConfigurationStoring {
    var selection: SavedModelSelection? = nil
    var endpoints: [EndpointConfiguration]
    var shouldFailLoad = true
    init(endpoints: [EndpointConfiguration]) { self.endpoints = endpoints }
    func setShouldFailLoad(_ value: Bool) { shouldFailLoad = value }
    func loadSavedSelection() async -> SavedModelSelection? { selection }
    func loadSavedSelectionResult() async -> PersistedSelectionLoadResult { .init(selection: selection, errorDescription: nil) }
    func saveSelection(_ selection: SavedModelSelection) async throws { self.selection = selection }
    func loadEndpoints() async -> [EndpointConfiguration] { shouldFailLoad ? [] : endpoints }
    func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
        if shouldFailLoad { return .init(endpoints: [], errorDescription: "temporary read failure") }
        return .init(endpoints: endpoints, errorDescription: nil)
    }
    func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws { self.endpoints = endpoints }
}

private actor M4bSuspendingVertexDecideBackend: ModelBackend, AbortAwareReadinessProbing {
    nonisolated let id: BackendID
    nonisolated let latencyClass: BackendLatencyClass = .classADirectAPI
    private var latestToken: AbortToken?
    private var didEnter = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    init(id: BackendID) { self.id = id }
    func waitUntilEntered() async {
        if didEnter { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func isLatestTokenAborted() -> Bool { latestToken?.isAborted == true }
    func release() {
        let w = releaseWaiters; releaseWaiters.removeAll(); w.forEach { $0.resume() }
    }
    private func suspend(token: AbortToken) async {
        latestToken = token; didEnter = true
        let w = enteredWaiters; enteredWaiters.removeAll(); w.forEach { $0.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }
    func probeReadiness() async -> BackendReadiness { .ready }
    func probeReadiness(abortToken: AbortToken) async -> BackendReadiness { .ready }
    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsStillImages: true, structuredOutput: .jsonSchema, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        ProvenanceBadge(brainLabel: "Vertex AI (proj-1/us-central1)", payerLabel: "GCP Billing (proj-1)", transmittedModalities: [.systemPrompt], transmitsExternally: true, sourceEndpointID: id.configuredEndpointID)
    }
    func countTokens(for payload: PromptPayload) async -> Int { 0 }
    nonisolated func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { c in
            Task {
                await self.suspend(token: abortToken)
                c.finish(throwing: ProviderError.networkError("should not surface after abort"))
            }
        }
    }
    func cancelActiveTurn() async {}
}

private actor M4bButtonPerception: PerceptionCapturing {
    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        let confirm = CandidateElement(
            id: "#e1", snapshotEpoch: epoch, pid: 10, bundleID: "app.test",
            windowID: 1, role: "AXButton", title: "Confirm",
            screenRectPt: .init(x: 10, y: 10, width: 80, height: 28)
        )
        let extras = (2...8).map { idx in
            CandidateElement(
                id: "#e\(idx)", snapshotEpoch: epoch, pid: 10, bundleID: "app.test",
                windowID: 1, role: "AXButton", title: "Option \(idx)",
                screenRectPt: .init(x: 10, y: 10 + Double(idx * 32), width: 80, height: 28)
            )
        }
        return ObservationSnapshot(
            epoch: epoch, capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: 10, frontmostBundleID: "app.test", frontmostAppName: "Test",
            windowID: 1, windowTitle: "Win", isPartialSnapshot: false, candidates: [confirm] + extras
        )
    }
}

private actor M4bRecordingMotor: MotorExecuting {
    private(set) var executeCalls: Int = 0
    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        executeCalls += 1
        return .aborted(nil)
    }
    func setComposerMotorHold(_ isHeld: Bool) async {}
    func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?],
        snapshotEpoch: UInt64,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken,
        onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
    ) async -> [MotorDispatchRecord] { [] }
    func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
}

private actor M4bPostDecideProvenanceSuspendingVertexBackend: ModelBackend, AbortAwareReadinessProbing {
    nonisolated let id: BackendID
    nonisolated let latencyClass: BackendLatencyClass = .classADirectAPI
    private var armedAfterDecide = false
    private var didDecideComplete = false
    private var didEnterProvenance = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    init(id: BackendID) { self.id = id }
    func armSuspendAfterDecide() { armedAfterDecide = true; didDecideComplete = false; didEnterProvenance = false }
    func waitUntilProvenanceEntered() async {
        if didEnterProvenance { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func releaseProvenance() {
        let w = releaseWaiters; releaseWaiters.removeAll(); w.forEach { $0.resume() }
    }
    private func markDecided() { didDecideComplete = true }
    func probeReadiness() async -> BackendReadiness { .ready }
    func probeReadiness(abortToken: AbortToken) async -> BackendReadiness { .ready }
    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsStillImages: true, structuredOutput: .jsonSchema, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        if armedAfterDecide && didDecideComplete {
            armedAfterDecide = false
            didEnterProvenance = true
            let w = enteredWaiters; enteredWaiters.removeAll(); w.forEach { $0.resume() }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return ProvenanceBadge(
            brainLabel: "Vertex AI (proj-1/us-central1)", payerLabel: "GCP Billing (proj-1)",
            transmittedModalities: [.systemPrompt], transmitsExternally: true,
            sourceEndpointID: id.configuredEndpointID
        )
    }
    func countTokens(for payload: PromptPayload) async -> Int { 0 }
    nonisolated func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { c in
            Task {
                await self.markDecided()
                c.yield(.completed(StepDecision(
                    mode: .act, replyText: "clicking",
                    action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                ), promptTokens: 5))
                c.finish()
            }
        }
    }
    func cancelActiveTurn() async {}
}

private actor M4bSuspendingScreenCapturer: ScreenCapturing {
    private var didEnter = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {}
    func currentSamplingMode() async -> CaptureStreamSamplingMode { .inactiveZeroFPS }
    func waitUntilLumaEntered() async {
        if didEnter { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func releaseLuma() {
        let w = releaseWaiters; releaseWaiters.removeAll(); w.forEach { $0.resume() }
    }
    func latestStreamLumaGrid() async -> LumaGrid64x36? {
        if !didEnter {
            didEnter = true
            let w = enteredWaiters; enteredWaiters.removeAll(); w.forEach { $0.resume() }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return nil
    }
    func captureROIPNG(
        scope: ROICropScope,
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?,
        cropID: String,
        pixelScaleOverride: Double?
    ) async -> (crop: CropTransform, pngData: Data, lumaGrid: LumaGrid64x36, metadata: CapturedFrameMetadata)? {
        nil
    }
}

private struct M4bNoopPostActionVerifier: PostActionVerifying {
    func verifyPostAction(
        preActionAXDigest: AXSnapshotDigest,
        preActionLumaGrid: LumaGrid64x36?,
        targetPID: Int32?,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?,
        priorConsecutiveZeroDeltaStrikes: Int,
        abortToken: AbortToken,
        samplePostState: @escaping @Sendable () async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?)
    ) async -> PostActionVerificationOutcome {
        .aborted
    }
}

private actor M4bErrorThenSuspendingProvenanceVertexBackend: ModelBackend, AbortAwareReadinessProbing {
    nonisolated let id: BackendID
    nonisolated let latencyClass: BackendLatencyClass = .classADirectAPI
    private var armedAfterError = false
    private var didThrow = false
    private var didEnterProvenance = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    init(id: BackendID) { self.id = id }
    func armSuspendAfterError() { armedAfterError = true; didThrow = false; didEnterProvenance = false }
    func waitUntilProvenanceEntered() async {
        if didEnterProvenance { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func releaseProvenance() {
        let w = releaseWaiters; releaseWaiters.removeAll(); w.forEach { $0.resume() }
    }
    private func markThrew() { didThrow = true }
    func probeReadiness() async -> BackendReadiness { .ready }
    func probeReadiness(abortToken: AbortToken) async -> BackendReadiness { .ready }
    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsStillImages: true, structuredOutput: .jsonSchema, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        if armedAfterError && didThrow {
            armedAfterError = false
            didEnterProvenance = true
            let w = enteredWaiters; enteredWaiters.removeAll(); w.forEach { $0.resume() }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return ProvenanceBadge(
            brainLabel: "Vertex AI (proj-1/us-central1)", payerLabel: "GCP Billing (proj-1)",
            transmittedModalities: [.systemPrompt], transmitsExternally: true,
            sourceEndpointID: id.configuredEndpointID
        )
    }
    func countTokens(for payload: PromptPayload) async -> Int { 0 }
    nonisolated func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { c in
            Task {
                await self.markThrew()
                c.finish(throwing: URLError(.timedOut))
            }
        }
    }
    func cancelActiveTurn() async {}
}

private actor M4bScopeUpdatingVertexBackend: ModelBackend, AbortAwareReadinessProbing {
    nonisolated let id: BackendID
    nonisolated let latencyClass: BackendLatencyClass = .classADirectAPI
    private var resolvedScopes: [String] = []
    private let errorAfterResolvingScopes: ProviderError?
    init(id: BackendID, errorAfterResolvingScopes: ProviderError? = nil) {
        self.id = id
        self.errorAfterResolvingScopes = errorAfterResolvingScopes
    }
    func probeReadiness() async -> BackendReadiness { .ready }
    func probeReadiness(abortToken: AbortToken) async -> BackendReadiness { .ready }
    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsStillImages: true, structuredOutput: .jsonSchema, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        let adc = VertexADCStatusSummary(
            projectID: "proj-1", location: "us-central1", credentialType: "authorized_user",
            principalHint: "dev@example.com", resolvedScopes: resolvedScopes,
            billingProjectNotice: "GCP Billing (proj-1)", credentialSourceLabel: "adc"
        )
        return ProvenanceBadge(
            brainLabel: "Vertex AI (proj-1/us-central1)", payerLabel: "GCP Billing (proj-1)",
            transmittedModalities: [.systemPrompt], transmitsExternally: true,
            vertexADCDisclosure: adc, sourceEndpointID: id.configuredEndpointID
        )
    }
    func countTokens(for payload: PromptPayload) async -> Int { 0 }
    private func markScopesResolved() { resolvedScopes = ["https://www.googleapis.com/auth/cloud-platform"] }
    nonisolated func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { c in
            Task {
                await self.markScopesResolved()
                if let err = self.errorAfterResolvingScopes {
                    c.finish(throwing: err)
                    return
                }
                c.yield(.completed(StepDecision(mode: .done, replyText: "ok"), promptTokens: 5))
                c.finish()
            }
        }
    }
    func cancelActiveTurn() async {}
}
