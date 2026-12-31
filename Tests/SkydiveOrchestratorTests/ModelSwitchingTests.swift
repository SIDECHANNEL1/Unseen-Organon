import CoreGraphics
import Foundation
import SkydiveAudio
import SkydiveCore
import SkydiveOrchestrator
import XCTest
import os

// MARK: - Deterministic Offline Test Doubles for ModelSwitchingTests

private actor SwitchingPerceptionCapturer: PerceptionCapturing {
    private var candidates: [CandidateElement]
    private var roiCrop: CropTransform?
    private(set) var capturedSnapshots: [ObservationSnapshot] = []

    init(
        candidates: [CandidateElement] = [],
        roiCrop: CropTransform? = nil
    ) {
        self.candidates = candidates
        self.roiCrop = roiCrop
    }

    func setDesktopState(
        candidates: [CandidateElement],
        roiCrop: CropTransform? = nil
    ) {
        self.candidates = candidates
        self.roiCrop = roiCrop
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        let stamped = candidates.map { candidate -> CandidateElement in
            var copy = candidate
            copy.snapshotEpoch = epoch
            return copy
        }
        let snapshot = ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: 4100,
            frontmostBundleID: "app.skydive.test-target",
            frontmostAppName: "TestTarget",
            windowID: 55,
            windowTitle: "Workspace",
            isPartialSnapshot: false,
            candidates: stamped,
            roiCrop: roiCrop
        )
        capturedSnapshots.append(snapshot)
        return snapshot
    }
}

private enum SwitchingBackendTurnMode: Sendable {
    case scripted([DecisionStreamEvent])
    case failing(ProviderError)
    case manual
}

private struct SwitchingBackendState: Sendable {
    var readiness: BackendReadiness
    var acceptsStillImages: Bool
    var mode: SwitchingBackendTurnMode
    var badge: ProvenanceBadge
    var receivedRequests: [DecisionRequest] = []
    var cancelActiveTurnCalls: Int = 0
    var activeContinuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation?
    var streamStartWaiters: [CheckedContinuation<Void, Never>] = []
}

private final class SwitchingMockModelBackend: ModelBackend, Sendable {
    let id: BackendID
    let latencyClass: BackendLatencyClass
    private let lock: OSAllocatedUnfairLock<SwitchingBackendState>

    init(
        id: BackendID,
        latencyClass: BackendLatencyClass = .classADirectAPI,
        readiness: BackendReadiness = .ready,
        acceptsStillImages: Bool = true,
        mode: SwitchingBackendTurnMode = .scripted([]),
        badge: ProvenanceBadge
    ) {
        self.id = id
        self.latencyClass = latencyClass
        self.lock = OSAllocatedUnfairLock(
            initialState: SwitchingBackendState(
                readiness: readiness,
                acceptsStillImages: acceptsStillImages,
                mode: mode,
                badge: badge
            )
        )
    }

    func setReadiness(_ readiness: BackendReadiness) {
        lock.withLock { $0.readiness = readiness }
    }

    func setMode(_ mode: SwitchingBackendTurnMode) {
        lock.withLock { $0.mode = mode }
    }

    func cancelCallCount() -> Int {
        lock.withLock { $0.cancelActiveTurnCalls }
    }

    func receivedRequests() -> [DecisionRequest] {
        lock.withLock { $0.receivedRequests }
    }

    func waitForManualStreamStart() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyOpen = lock.withLock { state -> Bool in
                if state.activeContinuation != nil {
                    return true
                }
                state.streamStartWaiters.append(continuation)
                return false
            }
            if alreadyOpen {
                continuation.resume()
            }
        }
    }

    func yieldManualEvent(_ event: DecisionStreamEvent) {
        let cont = lock.withLock { $0.activeContinuation }
        cont?.yield(event)
    }

    func finishManualStream(throwing error: (any Error)? = nil) {
        let cont = lock.withLock { state -> AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation? in
            let existing = state.activeContinuation
            state.activeContinuation = nil
            return existing
        }
        if let error {
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }

    func probeReadiness() async -> BackendReadiness {
        lock.withLock { $0.readiness }
    }

    func capabilities() async -> CapabilityDescriptor {
        let acceptsImages = lock.withLock { $0.acceptsStillImages }
        return CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: acceptsImages,
            structuredOutput: (id == .appleFoundationModels) ? .generable : .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 8_192,
            tokenCounter: (id == .appleFoundationModels) ? .exactRuntime : .calibratedHeuristic,
            allowsConcurrentTurns: id != .appleFoundationModels
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        let (base, acceptsImages) = lock.withLock { ($0.badge, $0.acceptsStillImages) }
        var copy = base
        copy.activeCustomRuleCount = activeCustomRuleCount
        if activeCustomRuleCount > 0 && copy.transmitsExternally {
            copy.transmittedModalities.insert(.customInstructions)
        }
        if imageAttached && acceptsImages && copy.transmitsExternally {
            copy.transmittedModalities.insert(.stillImageROI)
        }
        copy.formattedSentSummary = ProvenanceBadge.formatSentSummary(
            transmitsExternally: copy.transmitsExternally,
            transmittedModalities: copy.transmittedModalities,
            activeCustomRuleCount: activeCustomRuleCount
        )
        return copy
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        160
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        let mode = lock.withLock { state -> SwitchingBackendTurnMode in
            state.receivedRequests.append(request)
            return state.mode
        }

        switch mode {
        case .scripted(let events):
            return AsyncThrowingStream { continuation in
                for event in events {
                    continuation.yield(event)
                }
                continuation.finish()
            }

        case .failing(let providerError):
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: providerError)
            }

        case .manual:
            return AsyncThrowingStream { continuation in
                let waiters = self.lock.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.activeContinuation = continuation
                    let copy = state.streamStartWaiters
                    state.streamStartWaiters.removeAll()
                    return copy
                }
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }
    }

    func cancelActiveTurn() async {
        lock.withLock { state in
            state.cancelActiveTurnCalls += 1
        }
    }
}

private struct SwitchingExecutedMotorAction: Sendable, Equatable {
    var action: ActionSpec
    var candidateID: String?
    var candidateRectPt: CGRect?
    var snapshotEpoch: UInt64
    var stepIndex: Int
}

private actor SwitchingSpyMotorExecutor: MotorExecuting {
    private(set) var executedActions: [SwitchingExecutedMotorAction] = []
    private(set) var isComposerHeld: Bool = false
    private(set) var composerHoldTransitions: [Bool] = []
    private var dispatchLog: [MotorDispatchRecord] = []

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
        executedActions.append(
            SwitchingExecutedMotorAction(
                action: action,
                candidateID: candidate?.id,
                candidateRectPt: candidate?.screenRectPt,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex
            )
        )
        let record = MotorDispatchRecord(
            stepIndex: stepIndex,
            kind: .axPerformPress,
            emittedAtContinuousTicks: MonotonicTime.nowTicks()
        )
        dispatchLog.append(record)
        return .executed(record)
    }

    func setComposerMotorHold(_ isHeld: Bool) async {
        isComposerHeld = isHeld
        composerHoldTransitions.append(isHeld)
    }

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
        let drained = dispatchLog
        dispatchLog.removeAll()
        return drained
    }
}

private actor SpyConfigurationStore: ProviderConfigurationStoring {
    private var storedSelection: SavedModelSelection?
    private var storedEndpoints: [EndpointConfiguration]
    private(set) var saveSelectionHistory: [SavedModelSelection] = []
    private(set) var saveEndpointsCallCount: Int = 0

    init(
        initialSelection: SavedModelSelection? = nil,
        initialEndpoints: [EndpointConfiguration] = []
    ) {
        self.storedSelection = initialSelection
        self.storedEndpoints = initialEndpoints
    }

    func loadSavedSelection() async -> SavedModelSelection? {
        storedSelection
    }

    func loadSavedSelectionResult() async -> PersistedSelectionLoadResult {
        PersistedSelectionLoadResult(selection: storedSelection, errorDescription: nil)
    }

    func saveSelection(_ selection: SavedModelSelection) async throws {
        storedSelection = selection
        saveSelectionHistory.append(selection)
    }

    func loadEndpoints() async -> [EndpointConfiguration] {
        storedEndpoints
    }

    func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
        PersistedEndpointsLoadResult(endpoints: storedEndpoints, errorDescription: nil)
    }

    func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
        storedEndpoints = endpoints
        saveEndpointsCallCount += 1
    }
}

private actor SpyModelBackendBuilder: KeychainReadableBackendBuilding {
    private var appleFMBackend: any ModelBackend
    private var endpointBackends: [UUID: any ModelBackend]
    private var failingEndpoints: [UUID: ProviderError]
    private var keychainMode: KeychainPersistenceMode
    private(set) var requestedSelections: [SavedModelSelection] = []
    private(set) var storedKeysByOrigin: [CanonicalOrigin: String] = [:]
    private(set) var clearedOrigins: [CanonicalOrigin] = []

    init(
        appleFMBackend: any ModelBackend,
        endpointBackends: [UUID: any ModelBackend] = [:],
        failingEndpoints: [UUID: ProviderError] = [:],
        keychainMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    ) {
        self.appleFMBackend = appleFMBackend
        self.endpointBackends = endpointBackends
        self.failingEndpoints = failingEndpoints
        self.keychainMode = keychainMode
    }

    func registerBackend(_ backend: any ModelBackend, for endpointID: UUID) {
        endpointBackends[endpointID] = backend
    }

    func makeBackend(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> any ModelBackend {
        requestedSelections.append(selection)
        switch selection {
        case .appleFoundationModels:
            return appleFMBackend
        case .configuredEndpoint(let endpointID):
            if let explicitError = failingEndpoints[endpointID] {
                throw explicitError
            }
            guard endpoints.contains(where: { $0.id == endpointID }),
                  let registered = endpointBackends[endpointID] else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            return registered
        }
    }

    func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
        guard let origin = CanonicalOrigin(url: originURL) else {
            throw ProviderError.networkError("Invalid origin URL")
        }
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            storedKeysByOrigin[origin] = trimmed
        } else {
            storedKeysByOrigin.removeValue(forKey: origin)
            clearedOrigins.append(origin)
        }
        return keychainMode
    }

    func clearAPIKey(for originURL: URL) async throws {
        if let origin = CanonicalOrigin(url: originURL) {
            storedKeysByOrigin.removeValue(forKey: origin)
            clearedOrigins.append(origin)
        }
    }

    func loadAPIKey(for originURL: URL) async throws -> String? {
        guard let origin = CanonicalOrigin(url: originURL) else { return nil }
        return storedKeysByOrigin[origin]
    }

    func currentKeychainMode() async -> KeychainPersistenceMode {
        keychainMode
    }
}

private final class AlwaysGrantedPermissionChecker: PermissionChecking, Sendable {
    func isGranted(_ kind: PermissionKind) -> Bool { true }
    func hasAudioInputDevice() -> Bool { true }
    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

private actor YieldingConfigurationStore: ProviderConfigurationStoring {
    private var selection: SavedModelSelection? = nil
    private var endpoints: [EndpointConfiguration] = []
    private let yieldsOnSaveEndpoints: Int
    private(set) var operationLog: [String] = []

    init(yieldsOnSaveEndpoints: Int = 12) {
        self.yieldsOnSaveEndpoints = max(1, yieldsOnSaveEndpoints)
    }

    func loadSavedSelection() async -> SavedModelSelection? {
        await loadSavedSelectionResult().selection
    }

    func loadSavedSelectionResult() async -> PersistedSelectionLoadResult {
        operationLog.append("loadSavedSelection")
        return PersistedSelectionLoadResult(selection: selection, errorDescription: nil)
    }

    func saveSelection(_ selection: SavedModelSelection) async throws {
        operationLog.append("saveSelection")
        self.selection = selection
    }

    func loadEndpoints() async -> [EndpointConfiguration] {
        await loadEndpointsResult().endpoints
    }

    func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
        operationLog.append("loadEndpoints")
        return PersistedEndpointsLoadResult(endpoints: endpoints, errorDescription: nil)
    }

    func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
        for _ in 0..<yieldsOnSaveEndpoints {
            await Task.yield()
        }
        operationLog.append("saveEndpoints(\(endpoints.count))")
        self.endpoints = endpoints
    }
}

// MARK: - ModelSwitchingTests

final class ModelSwitchingTests: XCTestCase {
    private func makeButtonCandidate(
        id: String = "#e1",
        title: String = "Step 1",
        rectPt: CGRect = CGRect(x: 160, y: 220, width: 96, height: 36)
    ) -> CandidateElement {
        CandidateElement(
            id: id,
            snapshotEpoch: 1,
            pid: 4100,
            bundleID: "app.skydive.test-target",
            windowID: 55,
            role: "AXButton",
            title: title,
            enabled: true,
            focused: false,
            screenRectPt: rectPt
        )
    }

    @MainActor
    func testFirstLaunchDefaultsToAppleFMWithZeroLMStudioPromotionAndZeroSilentFallback() async {
        let lmStudioEndpoint = EndpointConfiguration(
            preset: .lmStudio,
            baseURLString: "http://127.0.0.1:1234/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "local-vlm"
        )
        let appleFMBackend = SwitchingMockModelBackend(
            id: .appleFoundationModels,
            latencyClass: .classBLocalOrFM,
            readiness: .unavailable(.modelNotReady),
            mode: .failing(.modelUnavailable(.modelNotReady)),
            badge: .appleFoundationModelsDefault
        )
        let lmStudioBackend = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: lmStudioEndpoint.id),
            latencyClass: .classBLocalOrFM,
            readiness: .ready,
            mode: .scripted([.completed(StepDecision(mode: .done, replyText: "Done."), promptTokens: 80)]),
            badge: ProvenanceBadge(
                brainLabel: "LM Studio -> 127.0.0.1:1234",
                payerLabel: "Local Hardware",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: false
            )
        )

        // First launch: `initialSelection == nil`, even if passive presets exist in endpoints list.
        let configStore = SpyConfigurationStore(
            initialSelection: nil,
            initialEndpoints: [lmStudioEndpoint]
        )
        let builder = SpyModelBackendBuilder(
            appleFMBackend: appleFMBackend,
            endpointBackends: [lmStudioEndpoint.id: lmStudioBackend]
        )

        let coordinator = SessionCoordinator(
            configurationStore: configStore,
            backendBuilder: builder,
            perception: SwitchingPerceptionCapturer(candidates: [makeButtonCandidate()]),
            motorExecutor: SwitchingSpyMotorExecutor(),
            permissionChecker: AlwaysGrantedPermissionChecker()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        let isFirstLaunch = await coordinator.isUsingFirstLaunchModelDefault()
        let savedHistory = await configStore.saveSelectionHistory
        XCTAssertTrue(isFirstLaunch)
        XCTAssertTrue(savedHistory.isEmpty, "First-launch Apple FM default must not write an implicit user selection")
        XCTAssertEqual(uiStore.savedModelSelection, .appleFoundationModels)
        XCTAssertEqual(uiStore.provenanceBadge.brainLabel, "Apple FM -> This Mac")
        XCTAssertEqual(uiStore.provenanceBadge.payerLabel, "Local Hardware")
        XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "0 bytes external")

        // Probing readiness or submitting a turn must pause fail-closed on `modelNotReady` with zero LM Studio fallback.
        uiStore.handleInlineControl(.recheckReadiness)
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.modelNotReady)))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Model Unavailable")
        XCTAssertEqual(
            uiStore.statePresentation.inlineBannerTitle,
            "Apple Foundation Model Not Ready (modelNotReady)"
        )
        XCTAssertEqual(
            uiStore.statePresentation.controlLabels,
            ["Re-check Readiness", "Select Model…"]
        )

        uiStore.submitUserText("Step 1 をクリック")
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.modelNotReady)))
        XCTAssertTrue(lmStudioBackend.receivedRequests().isEmpty, "Zero silent fallback to LM Studio allowed")
    }

    @MainActor
    func testExplicitSelectionPersistsAcrossRelaunchAndRestoresEphemeralKeychainDisclosure() async {
        let appleFMBackend = SwitchingMockModelBackend(
            id: .appleFoundationModels,
            latencyClass: .classBLocalOrFM,
            readiness: .unavailable(.modelNotReady),
            mode: .failing(.modelUnavailable(.modelNotReady)),
            badge: .appleFoundationModelsDefault
        )
        let openCodeEndpoint = EndpointConfiguration(
            displayName: "OpenCode Low-Cost",
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.opencode-zen.example.test/v1",
            apiStyle: .responses,
            modelIdentifier: "opencode-mini"
        )
        let openCodeBadge = ProvenanceBadge(
            brainLabel: "OpenCode Low-Cost -> api.opencode-zen.example.test",
            payerLabel: "User API Key",
            transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
            transmitsExternally: true
        )
        let openCodeBackend = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: openCodeEndpoint.id),
            latencyClass: .classADirectAPI,
            readiness: .ready,
            mode: .scripted([.completed(StepDecision(mode: .done, replyText: "Ready."), promptTokens: 112)]),
            badge: openCodeBadge
        )

        let ephemeralMode = KeychainPersistenceMode.sessionEphemeralFallback(
            reason: "errSecMissingEntitlement (-34018)"
        )
        let sharedStore = SpyConfigurationStore(initialSelection: nil, initialEndpoints: [])
        let sharedBuilder = SpyModelBackendBuilder(
            appleFMBackend: appleFMBackend,
            endpointBackends: [openCodeEndpoint.id: openCodeBackend],
            keychainMode: ephemeralMode
        )

        // Launch 1: First launch defaults to Apple FM (`modelNotReady`), user adds endpoint + API key and selects it.
        let coordinator1 = SessionCoordinator(
            configurationStore: sharedStore,
            backendBuilder: sharedBuilder,
            perception: SwitchingPerceptionCapturer(candidates: [makeButtonCandidate()]),
            motorExecutor: SwitchingSpyMotorExecutor(),
            permissionChecker: AlwaysGrantedPermissionChecker()
        )
        let uiStore1 = SessionUIStore(coordinator: coordinator1)
        uiStore1.handleInlineControl(.recheckReadiness)
        await uiStore1.flushCommands()
        XCTAssertEqual(uiStore1.sessionState, .paused(.modelUnavailable(.modelNotReady)))

        uiStore1.upsertEndpointConfiguration(openCodeEndpoint, apiKey: "sk-live-gate-test")
        uiStore1.selectModel(.configuredEndpoint(endpointID: openCodeEndpoint.id))
        await uiStore1.flushCommands()

        // Selecting a different model from `.paused(.modelUnavailable)` enters `.paused(.modelChanged)` and updates Provenance immediately.
        XCTAssertEqual(uiStore1.sessionState, .paused(.modelChanged))
        XCTAssertEqual(uiStore1.savedModelSelection, .configuredEndpoint(endpointID: openCodeEndpoint.id))
        XCTAssertEqual(uiStore1.provenanceBadge.brainLabel, "OpenCode Low-Cost -> api.opencode-zen.example.test")
        XCTAssertEqual(uiStore1.provenanceBadge.formattedSentSummary, "Text + AX/OCR")
        XCTAssertEqual(uiStore1.keychainPersistenceMode, ephemeralMode)

        let savedSelections = await sharedStore.saveSelectionHistory
        XCTAssertEqual(savedSelections, [.configuredEndpoint(endpointID: openCodeEndpoint.id)])

        // Launch 2 (simulated relaunch): Restores persisted endpoint selection instead of reverting to Apple FM.
        let coordinator2 = SessionCoordinator(
            configurationStore: sharedStore,
            backendBuilder: sharedBuilder,
            perception: SwitchingPerceptionCapturer(candidates: [makeButtonCandidate()]),
            motorExecutor: SwitchingSpyMotorExecutor(),
            permissionChecker: AlwaysGrantedPermissionChecker()
        )
        let uiStore2 = SessionUIStore(coordinator: coordinator2)
        await uiStore2.flushCommands()

        let isFirstLaunchOnRelaunch = await coordinator2.isUsingFirstLaunchModelDefault()
        XCTAssertFalse(isFirstLaunchOnRelaunch)
        XCTAssertEqual(uiStore2.savedModelSelection, .configuredEndpoint(endpointID: openCodeEndpoint.id))
        XCTAssertEqual(uiStore2.endpointConfigurations, [openCodeEndpoint])
        XCTAssertEqual(uiStore2.provenanceBadge.brainLabel, "OpenCode Low-Cost -> api.opencode-zen.example.test")
        XCTAssertEqual(uiStore2.keychainPersistenceMode, ephemeralMode)

        // User can also explicitly re-select Apple FM later and have that explicit choice persisted.
        uiStore2.selectModel(.appleFoundationModels)
        await uiStore2.flushCommands()
        let updatedSelections = await sharedStore.saveSelectionHistory
        XCTAssertEqual(updatedSelections.last, .appleFoundationModels)
        XCTAssertEqual(uiStore2.savedModelSelection, .appleFoundationModels)
        XCTAssertEqual(uiStore2.provenanceBadge.brainLabel, "Apple FM -> This Mac")
    }

    func testMidTaskThinkingSwitchCancelsTurnUpdatesProvenanceBeforeNextTurnAndReObservesFreshOnResume() async {
        let endpointA = EndpointConfiguration(
            displayName: "Endpoint A",
            preset: .openAICompatibleCustom,
            baseURLString: "https://model-a.example.test/v1",
            apiStyle: .responses,
            modelIdentifier: "model-a"
        )
        let endpointB = EndpointConfiguration(
            displayName: "Endpoint B",
            preset: .openAICompatibleCustom,
            baseURLString: "https://model-b.example.test/v1",
            apiStyle: .responses,
            modelIdentifier: "model-b"
        )

        let backendA = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: endpointA.id),
            mode: .manual,
            badge: ProvenanceBadge(
                brainLabel: "Endpoint A -> model-a.example.test",
                payerLabel: "User API Key",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: true
            )
        )
        let step2ClickDecision = StepDecision(
            mode: .act,
            replyText: "更新後の Step 2 をクリックします。",
            action: ActionSpec(target: .candidateID("#e2"), kind: .click)
        )
        let backendB = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: endpointB.id),
            mode: .scripted([.completed(step2ClickDecision, promptTokens: 194)]),
            badge: ProvenanceBadge(
                brainLabel: "Endpoint B -> model-b.example.test",
                payerLabel: "User API Key",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: true
            )
        )
        let appleFM = SwitchingMockModelBackend(
            id: .appleFoundationModels,
            latencyClass: .classBLocalOrFM,
            readiness: .unavailable(.modelNotReady),
            badge: .appleFoundationModelsDefault
        )

        let perception = SwitchingPerceptionCapturer(
            candidates: [makeButtonCandidate(id: "#e1", title: "Step 1")]
        )
        let motor = SwitchingSpyMotorExecutor()
        let store = SpyConfigurationStore(
            initialSelection: .configuredEndpoint(endpointID: endpointA.id),
            initialEndpoints: [endpointA, endpointB]
        )
        let builder = SpyModelBackendBuilder(
            appleFMBackend: appleFM,
            endpointBackends: [
                endpointA.id: backendA,
                endpointB.id: backendB
            ]
        )

        let coordinator = SessionCoordinator(
            configurationStore: store,
            backendBuilder: builder,
            perception: perception,
            motorExecutor: motor,
            permissionChecker: AlwaysGrantedPermissionChecker()
        )

        // Start Turn 1 on Backend A and pause inside the open stream while `.thinking`.
        let turn1Task = Task {
            await coordinator.submitUserText("ターゲットをクリックして")
        }
        await backendA.waitForManualStreamStart()
        backendA.yieldManualEvent(.replyPreviewDelta("古いモデルの途中応答…"))

        let previewDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await coordinator.currentTranscriptEntries().count < 2 && ContinuousClock.now < previewDeadline {
            await Task.yield()
        }

        let stateDuringTurn1 = await coordinator.currentState()
        XCTAssertEqual(stateDuringTurn1, .thinking)

        // Switch model mid-turn to Endpoint B.
        await coordinator.selectModel(.configuredEndpoint(endpointID: endpointB.id))

        let stateAfterSwitch = await coordinator.currentState()
        let badgeAfterSwitch = await coordinator.currentProvenanceBadge()
        let abortAfterSwitch = await coordinator.lastAbortEvent()
        XCTAssertEqual(stateAfterSwitch, .paused(.modelChanged))
        XCTAssertEqual(abortAfterSwitch?.branch, .modelSwitch)
        XCTAssertEqual(backendA.cancelCallCount(), 1)
        // Provenance MUST reflect Endpoint B BEFORE `[ Resume ]` / next turn construction.
        XCTAssertEqual(badgeAfterSwitch.brainLabel, "Endpoint B -> model-b.example.test")
        XCTAssertTrue(backendB.receivedRequests().isEmpty, "New backend must not fire until [ Resume ]")

        let presentation = SessionStatePresentation.resolve(for: stateAfterSwitch, modality: .text)
        XCTAssertEqual(presentation.hudPill, "Paused: Model Changed")
        XCTAssertEqual(presentation.inlineBannerTitle, "Model changed — review destination, then resume.")
        XCTAssertEqual(presentation.controlLabels, ["Resume", "Stop"])

        // Late stream events from cancelled Backend A must be dropped with zero motor execution.
        let staleDecision = StepDecision(
            mode: .act,
            replyText: "古いアクション",
            action: ActionSpec(target: .candidateID("#e1"), kind: .click)
        )
        backendA.yieldManualEvent(.completed(staleDecision, promptTokens: 140))
        backendA.finishManualStream()
        await turn1Task.value

        let rejectedLate = await coordinator.lateStreamDeltasRejected()
        let executedLate = await coordinator.lateStreamDeltasExecuted()
        let motorBeforeResume = await motor.executedActions
        XCTAssertGreaterThanOrEqual(rejectedLate, 1)
        XCTAssertEqual(executedLate, 0)
        XCTAssertTrue(motorBeforeResume.isEmpty)

        // Mutate live desktop state while paused so `[ Resume ]` must observe `#e2` at fresh epoch 2.
        let updatedRect = CGRect(x: 420, y: 310, width: 110, height: 40)
        await perception.setDesktopState(
            candidates: [makeButtonCandidate(id: "#e2", title: "Step 2", rectPt: updatedRect)]
        )

        await coordinator.resumeSession()

        let finalState = await coordinator.currentState()
        let snapshots = await perception.capturedSnapshots
        let executedAfterResume = await motor.executedActions
        let backendBRequests = backendB.receivedRequests()

        XCTAssertEqual(finalState, .idle)
        XCTAssertEqual(snapshots.map(\.epoch), [1, 2], "[ Resume ] after model switch must capture a fresh ObservationSnapshot")
        XCTAssertEqual(backendBRequests.count, 1)
        XCTAssertEqual(backendBRequests.first?.snapshotEpoch, 2)
        XCTAssertEqual(backendBRequests.first?.payload.candidates.map(\.id), ["#e2"])
        XCTAssertEqual(executedAfterResume.count, 1)
        XCTAssertEqual(executedAfterResume.first?.candidateID, "#e2")
        XCTAssertEqual(executedAfterResume.first?.candidateRectPt, updatedRect)
        XCTAssertEqual(executedAfterResume.first?.snapshotEpoch, 2)
    }

    func testMidTaskActingModelSwitchFlushesHeldMotorQueueWithZeroPreSwitchActions() async {
        let endpointA = EndpointConfiguration(
            displayName: "Endpoint A",
            preset: .openAICompatibleCustom,
            baseURLString: "https://a.example.test/v1",
            modelIdentifier: "model-a"
        )
        let endpointB = EndpointConfiguration(
            displayName: "Endpoint B",
            preset: .openAICompatibleCustom,
            baseURLString: "https://b.example.test/v1",
            modelIdentifier: "model-b"
        )

        let backendA = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: endpointA.id),
            mode: .manual,
            badge: ProvenanceBadge(
                brainLabel: "Endpoint A -> a.example.test",
                payerLabel: "User API Key",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: true
            )
        )
        let backendB = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: endpointB.id),
            mode: .scripted([
                .completed(
                    StepDecision(
                        mode: .act,
                        replyText: "新しいモデルで実行します。",
                        action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                    ),
                    promptTokens: 150
                )
            ]),
            badge: ProvenanceBadge(
                brainLabel: "Endpoint B -> b.example.test",
                payerLabel: "User API Key",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: true
            )
        )
        let appleFM = SwitchingMockModelBackend(
            id: .appleFoundationModels,
            latencyClass: .classBLocalOrFM,
            readiness: .unavailable(.modelNotReady),
            badge: .appleFoundationModelsDefault
        )

        let perception = SwitchingPerceptionCapturer(candidates: [makeButtonCandidate()])
        let motor = SwitchingSpyMotorExecutor()
        let store = SpyConfigurationStore(
            initialSelection: .configuredEndpoint(endpointID: endpointA.id),
            initialEndpoints: [endpointA, endpointB]
        )
        let builder = SpyModelBackendBuilder(
            appleFMBackend: appleFM,
            endpointBackends: [endpointA.id: backendA, endpointB.id: backendB]
        )

        let coordinator = SessionCoordinator(
            configurationStore: store,
            backendBuilder: builder,
            perception: perception,
            motorExecutor: motor,
            permissionChecker: AlwaysGrantedPermissionChecker()
        )

        let turnTask = Task {
            await coordinator.submitUserText("Step 1 をクリック")
        }
        await backendA.waitForManualStreamStart()

        // Hold motor queue via composer focus and let Backend A complete so session enters `.acting` with queued motor action.
        await coordinator.setComposerFocusAndTypingHold(isFocused: true, hasActiveTyping: true)
        backendA.yieldManualEvent(
            .completed(
                StepDecision(
                    mode: .act,
                    replyText: "Step 1 を押します。",
                    action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                ),
                promptTokens: 132
            )
        )
        backendA.finishManualStream()

        let actingDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await coordinator.currentState() != .acting && ContinuousClock.now < actingDeadline {
            await Task.yield()
        }
        let heldActingState = await coordinator.currentState()
        XCTAssertEqual(heldActingState, .acting)

        // Switch model while `.acting`: must flush motor hold, emit 0 stale clicks, update Provenance, and pause in `.modelChanged`.
        await coordinator.selectModel(.configuredEndpoint(endpointID: endpointB.id))
        await turnTask.value

        let postSwitchState = await coordinator.currentState()
        let isStillHeld = await motor.isComposerHeld
        let preResumeActions = await motor.executedActions
        let badge = await coordinator.currentProvenanceBadge()

        XCTAssertEqual(postSwitchState, .paused(.modelChanged))
        XCTAssertFalse(isStillHeld)
        XCTAssertTrue(preResumeActions.isEmpty, "Flushed pre-switch motor queue must execute 0 actions")
        XCTAssertEqual(badge.brainLabel, "Endpoint B -> b.example.test")

        await coordinator.resumeSession()
        let finalState = await coordinator.currentState()
        let snapshots = await perception.capturedSnapshots
        let postResumeActions = await motor.executedActions

        XCTAssertEqual(finalState, .idle)
        XCTAssertEqual(snapshots.map(\.epoch), [1, 2])
        XCTAssertEqual(postResumeActions.count, 1)
        XCTAssertEqual(postResumeActions.first?.snapshotEpoch, 2)
    }

    func testPausedVisionUnsupportedRecoverySwitchUpdatesProvenanceAndCapturesFreshSnapshot() async {
        let mlxTextOnlyEndpoint = EndpointConfiguration(
            preset: .mlxLM,
            baseURLString: "http://127.0.0.1:8080",
            apiStyle: .chatCompletions,
            modelIdentifier: "mlx-community/qwen2.5-7b",
            visionOverride: false
        )
        let visionEndpoint = EndpointConfiguration(
            displayName: "Vision VLM",
            preset: .openAICompatibleCustom,
            baseURLString: "https://vlm.example.test/v1",
            apiStyle: .responses,
            modelIdentifier: "vlm-pro",
            visionOverride: true
        )

        let mlxBackend = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: mlxTextOnlyEndpoint.id),
            latencyClass: .classBLocalOrFM,
            acceptsStillImages: false,
            mode: .scripted([]),
            badge: ProvenanceBadge(
                brainLabel: "MLX LM -> 127.0.0.1:8080",
                payerLabel: "Local Hardware",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: false
            )
        )
        let visionBackend = SwitchingMockModelBackend(
            id: .openAICompatible(endpointID: visionEndpoint.id),
            latencyClass: .classADirectAPI,
            acceptsStillImages: true,
            mode: .scripted([
                .completed(
                    StepDecision(
                        mode: .act,
                        replyText: "キャンバス上のグラフを選択します。",
                        action: ActionSpec(
                            target: .roiPoint(cropID: "roi_current", nx: 0.5, ny: 0.5),
                            kind: .click
                        )
                    ),
                    promptTokens: 310
                )
            ]),
            badge: ProvenanceBadge(
                brainLabel: "Vision VLM -> vlm.example.test",
                payerLabel: "User API Key",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates, .stillImageROI],
                transmitsExternally: true
            )
        )
        let appleFM = SwitchingMockModelBackend(
            id: .appleFoundationModels,
            latencyClass: .classBLocalOrFM,
            readiness: .unavailable(.modelNotReady),
            badge: .appleFoundationModelsDefault
        )

        let canvasCrop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 100),
            sizePt: CGSize(width: 400, height: 300),
            imageSizePx: CGSize(width: 800, height: 600)
        )
        let perception = SwitchingPerceptionCapturer(candidates: [], roiCrop: canvasCrop)
        let motor = SwitchingSpyMotorExecutor()
        let store = SpyConfigurationStore(
            initialSelection: .configuredEndpoint(endpointID: mlxTextOnlyEndpoint.id),
            initialEndpoints: [mlxTextOnlyEndpoint, visionEndpoint]
        )
        let builder = SpyModelBackendBuilder(
            appleFMBackend: appleFM,
            endpointBackends: [
                mlxTextOnlyEndpoint.id: mlxBackend,
                visionEndpoint.id: visionBackend
            ]
        )

        let coordinator = SessionCoordinator(
            configurationStore: store,
            backendBuilder: builder,
            perception: perception,
            motorExecutor: motor,
            permissionChecker: AlwaysGrantedPermissionChecker()
        )

        // 1. Visual ROI turn on text-only MLX LM blocks in `.paused(.visionUnsupported)`.
        await coordinator.submitUserText("グラフの凡例をクリックして")
        let blockedState = await coordinator.currentState()
        XCTAssertEqual(blockedState, .paused(.visionUnsupported))
        let blockedPresentation = SessionStatePresentation.resolve(for: blockedState, modality: .text)
        XCTAssertEqual(blockedPresentation.hudPill, "Paused: Vision Unsupported")
        XCTAssertEqual(
            blockedPresentation.inlineBannerTitle,
            "Selected Model Has No Image Input (Visual Step Blocked)"
        )
        XCTAssertEqual(blockedPresentation.controlLabels, ["Select Model…", "Stop"])
        XCTAssertTrue(mlxBackend.receivedRequests().isEmpty)

        // 2. Selecting a vision-capable model transitions to `.paused(.modelChanged)` and updates Provenance immediately.
        await coordinator.selectModel(.configuredEndpoint(endpointID: visionEndpoint.id))
        let changedState = await coordinator.currentState()
        let updatedBadge = await coordinator.currentProvenanceBadge()
        XCTAssertEqual(changedState, .paused(.modelChanged))
        XCTAssertEqual(updatedBadge.brainLabel, "Vision VLM -> vlm.example.test")

        // 3. Clicking `[ Resume ]` captures a fresh ObservationSnapshot (epoch 2) and completes the visual step.
        await coordinator.resumeSession()
        let finalState = await coordinator.currentState()
        let snapshots = await perception.capturedSnapshots
        let executedActions = await motor.executedActions

        XCTAssertEqual(finalState, .idle)
        XCTAssertEqual(snapshots.map(\.epoch), [1, 2])
        XCTAssertEqual(visionBackend.receivedRequests().first?.snapshotEpoch, 2)
        XCTAssertEqual(executedActions.count, 1)
        XCTAssertEqual(executedActions.first?.snapshotEpoch, 2)
    }

    func testMissingPersistedEndpointFailsClosedAndOriginEditClearsPreviousOriginKey() async throws {
        let missingEndpointID = UUID()
        let appleFM = SwitchingMockModelBackend(
            id: .appleFoundationModels,
            latencyClass: .classBLocalOrFM,
            readiness: .ready,
            mode: .scripted([.completed(StepDecision(mode: .done, replyText: "FM"), promptTokens: 50)]),
            badge: .appleFoundationModelsDefault
        )

        let store = SpyConfigurationStore(
            initialSelection: .configuredEndpoint(endpointID: missingEndpointID),
            initialEndpoints: []
        )
        let builder = SpyModelBackendBuilder(appleFMBackend: appleFM)
        let perception = SwitchingPerceptionCapturer(candidates: [makeButtonCandidate()])
        let motor = SwitchingSpyMotorExecutor()

        let coordinator = SessionCoordinator(
            configurationStore: store,
            backendBuilder: builder,
            perception: perception,
            motorExecutor: motor,
            permissionChecker: AlwaysGrantedPermissionChecker()
        )

        // Even though Apple FM is `.ready`, a broken persisted endpoint MUST fail closed with zero silent fallback.
        await coordinator.submitUserText("Step 1 をクリック")
        let failClosedState = await coordinator.currentState()
        XCTAssertEqual(failClosedState, .paused(.modelUnavailable(.runtimeMissingOrInvalid)))
        let presentation = SessionStatePresentation.resolve(for: failClosedState, modality: .text)
        XCTAssertEqual(presentation.hudPill, "Paused: Model Unavailable")
        XCTAssertEqual(
            presentation.inlineBannerTitle,
            "Selected Runtime Unavailable, Unsigned, or Uncontainable"
        )
        XCTAssertTrue(appleFM.receivedRequests().isEmpty, "Must never fall back silently to Apple FM")

        // Verify origin-pinned key clearing when an endpoint's canonical origin is edited.
        let editableID = UUID()
        let originAConfig = EndpointConfiguration(
            id: editableID,
            displayName: "Custom Endpoint",
            preset: .openAICompatibleCustom,
            baseURLString: "https://origin-a.example.test/v1",
            modelIdentifier: "m1"
        )
        await coordinator.upsertEndpointConfiguration(originAConfig, apiKey: "sk-origin-a")
        let storedBeforeEdit = await builder.storedKeysByOrigin
        let originA = try XCTUnwrap(CanonicalOrigin(urlString: "https://origin-a.example.test/v1"))
        XCTAssertEqual(storedBeforeEdit[originA], "sk-origin-a")

        var originBConfig = originAConfig
        originBConfig.baseURLString = "https://origin-b.example.test:8443/v1"
        await coordinator.upsertEndpointConfiguration(originBConfig, apiKey: nil)

        let storedAfterEdit = await builder.storedKeysByOrigin
        let clearedOrigins = await builder.clearedOrigins
        let originB = try XCTUnwrap(CanonicalOrigin(urlString: "https://origin-b.example.test:8443/v1"))
        XCTAssertNil(storedAfterEdit[originA], "Editing canonical origin must clear previous origin's API key")
        XCTAssertNil(storedAfterEdit[originB], "Previous origin key must never migrate to new origin")
        XCTAssertEqual(clearedOrigins, [originA])
    }

    @MainActor
    func testSessionUIStoreExecutesBackToBackCommandsInStrictFIFOOrder() async {
        for round in 1...10 {
            let appleFM = SwitchingMockModelBackend(
                id: .appleFoundationModels,
                latencyClass: .classBLocalOrFM,
                readiness: .unavailable(.modelNotReady),
                mode: .failing(.modelUnavailable(.modelNotReady)),
                badge: .appleFoundationModelsDefault
            )
            let endpoint = EndpointConfiguration(
                displayName: "FIFO Round \(round)",
                preset: .ollama,
                baseURLString: "http://127.0.0.1:11434/v1",
                apiStyle: .chatCompletions,
                modelIdentifier: "qwen3-coder:480b-cloud",
                externalRouteAcknowledged: false
            )
            let clickDecision = StepDecision(
                mode: .act,
                replyText: "FIFO Step 1 をクリックします。",
                action: ActionSpec(target: .candidateID("#e1"), kind: .click)
            )
            let endpointBackend = SwitchingMockModelBackend(
                id: .openAICompatible(endpointID: endpoint.id),
                latencyClass: .classADirectAPI,
                readiness: .ready,
                mode: .scripted([.completed(clickDecision, promptTokens: 168)]),
                badge: ProvenanceBadge(
                    brainLabel: "FIFO Round \(round) -> 127.0.0.1:11434",
                    payerLabel: "User API Key",
                    transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                    transmitsExternally: true
                )
            )

            let yieldingStore = YieldingConfigurationStore(yieldsOnSaveEndpoints: 12)
            let builder = SpyModelBackendBuilder(
                appleFMBackend: appleFM,
                endpointBackends: [endpoint.id: endpointBackend],
                keychainMode: .sessionEphemeralFallback(reason: "errSecMissingEntitlement (-34018)")
            )
            let perception = SwitchingPerceptionCapturer(candidates: [makeButtonCandidate()])
            let motor = SwitchingSpyMotorExecutor()

            let coordinator = SessionCoordinator(
                configurationStore: yieldingStore,
                backendBuilder: builder,
                perception: perception,
                motorExecutor: motor,
                permissionChecker: AlwaysGrantedPermissionChecker()
            )
            let uiStore = SessionUIStore(coordinator: coordinator)

            // Dispatch dependent commands synchronously back-to-back before any `await`:
            // C1 (`upsertEndpointConfiguration` with 12 yields in `saveEndpoints`) MUST complete before
            // C2 (`selectModel`), C3 (`acknowledgeExternalRoute`), C4 (`resumeSession`), and C5 (`submitUserText`).
            uiStore.handleInlineControl(.recheckReadiness)
            uiStore.upsertEndpointConfiguration(endpoint, apiKey: "sk-fifo-\(round)")
            uiStore.selectModel(.configuredEndpoint(endpointID: endpoint.id))
            uiStore.acknowledgeExternalRoute(for: endpoint.id)
            uiStore.resumeSession()
            uiStore.submitUserText("Step 1 をクリック")
            await uiStore.flushCommands()

            let storeOps = await yieldingStore.operationLog
            let executedMotorActions = await motor.executedActions
            XCTAssertEqual(
                storeOps,
                [
                    "loadEndpoints",
                    "loadSavedSelection",
                    "saveEndpoints(1)",
                    "saveSelection",
                    "saveEndpoints(1)"
                ],
                "Round \(round) violated FIFO coordinator execution order"
            )
            XCTAssertEqual(uiStore.savedModelSelection, .configuredEndpoint(endpointID: endpoint.id))
            XCTAssertEqual(uiStore.provenanceBadge.brainLabel, "FIFO Round \(round) -> 127.0.0.1:11434")
            XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "Text + AX/OCR")
            XCTAssertEqual(uiStore.provenanceBadge.externalHopWarning, "External: Ollama Cloud")
            XCTAssertEqual(uiStore.sessionState, .idle)
            XCTAssertEqual(executedMotorActions.count, 1)
            XCTAssertEqual(endpointBackend.receivedRequests().count, 1)
        }
    }

    func testRound3_A2_StaleSeqValidationAndKeychainRollbackOnNonRetryableRejection() async throws {
        let ep = EndpointConfiguration(
            displayName: "API Ep", preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.test/v1", apiStyle: .responses, modelIdentifier: "gpt-4.1"
        )
        let origin = try XCTUnwrap(ep.canonicalOrigin)
        let appleFM = SwitchingMockModelBackend(id: .appleFoundationModels, latencyClass: .classBLocalOrFM, readiness: .ready, badge: .appleFoundationModelsDefault)

        // 1. Stale operationSequence with invalid model identifier must NOT mutate Keychain.
        let store1 = SpyConfigurationStore(initialEndpoints: [ep])
        let builder1 = SpyModelBackendBuilder(appleFMBackend: appleFM)
        let ctrl1 = ModelSwitchController(configurationStore: store1, backendBuilder: builder1)
        let readiness = SystemReadinessController()
        _ = await ctrl1.upsertEndpointConfiguration(ep, apiKey: "sk-original", readinessController: readiness, operationSequence: 10)
        var invalidStale = ep
        invalidStale.modelIdentifier = "sk-secret-invalid-model"
        _ = await ctrl1.upsertEndpointConfiguration(invalidStale, apiKey: "sk-attacker", readinessController: readiness, operationSequence: 5)
        let keyAfterStale = await builder1.storedKeysByOrigin[origin]
        XCTAssertEqual(keyAfterStale, "sk-original")

        // 2. Non-retryable saveEndpoints rejection rolls back Keychain API key to its prior value.
        actor RejectOnSecondSaveStore: ProviderConfigurationStoring {
            var stored: [EndpointConfiguration]
            var calls = 0
            init(_ eps: [EndpointConfiguration]) { self.stored = eps }
            func loadSavedSelection() async -> SavedModelSelection? { nil }
            func loadSavedSelectionResult() async -> PersistedSelectionLoadResult { .init(selection: nil, errorDescription: nil) }
            func saveSelection(_ selection: SavedModelSelection) async throws {}
            func loadEndpoints() async -> [EndpointConfiguration] { stored }
            func loadEndpointsResult() async -> PersistedEndpointsLoadResult { .init(endpoints: stored, errorDescription: nil) }
            func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
                calls += 1
                if calls >= 2 { throw ModelSwitchController.credentialsRejectedErrorForTesting("rejected") }
                stored = endpoints
            }
        }
        let store2 = RejectOnSecondSaveStore([ep])
        let builder2 = SpyModelBackendBuilder(appleFMBackend: appleFM)
        let ctrl2 = ModelSwitchController(configurationStore: store2, backendBuilder: builder2)
        _ = await ctrl2.upsertEndpointConfiguration(ep, apiKey: "sk-before-reject", readinessController: readiness)
        var edited = ep
        edited.displayName = "API Ep Edited"
        let outcome = await ctrl2.upsertEndpointConfiguration(edited, apiKey: "sk-should-rollback", readinessController: readiness)
        XCTAssertEqual(outcome.endpoints.first?.displayName, "API Ep")
        let keyAfterRollback = await builder2.storedKeysByOrigin[origin]
        XCTAssertEqual(keyAfterRollback, "sk-before-reject")
    }

    func testRound4_A2_UnreadableKeyRollbackFailureOlderOpAndConcurrentUpdate() async throws {
        let ep = EndpointConfiguration(
            displayName: "API Ep", preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.test/v1", apiStyle: .responses, modelIdentifier: "gpt-4.1"
        )
        let origin = try XCTUnwrap(ep.canonicalOrigin)
        let appleFM = SwitchingMockModelBackend(id: .appleFoundationModels, latencyClass: .classBLocalOrFM, readiness: .ready, badge: .appleFoundationModelsDefault)
        let readiness = SystemReadinessController()

        actor FaultingKeychainBuilder: KeychainReadableBackendBuilding {
            let appleFM: any ModelBackend
            var keys: [CanonicalOrigin: String] = [:]
            var cleared: [CanonicalOrigin] = []
            var failLoad = false
            var failStoreOnCall: Int? = nil
            var storeCalls = 0
            init(_ appleFM: any ModelBackend) { self.appleFM = appleFM }
            func makeBackend(for selection: SavedModelSelection, endpoints: [EndpointConfiguration]) async throws -> any ModelBackend { appleFM }
            func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
                storeCalls += 1
                if let target = failStoreOnCall, storeCalls == target {
                    throw ProviderError.networkError("keychain rollback write failed")
                }
                if let origin = CanonicalOrigin(url: originURL), let k = apiKey, !k.isEmpty { keys[origin] = k }
                return .systemDataProtectionKeychain
            }
            func clearAPIKey(for originURL: URL) async throws {
                if let origin = CanonicalOrigin(url: originURL) {
                    keys.removeValue(forKey: origin)
                    cleared.append(origin)
                }
            }
            func loadAPIKey(for originURL: URL) async throws -> String? {
                if failLoad { throw ProviderError.networkError("keychain read denied") }
                guard let origin = CanonicalOrigin(url: originURL) else { return nil }
                return keys[origin]
            }
            func currentKeychainMode() async -> KeychainPersistenceMode { .systemDataProtectionKeychain }
            func setFailLoad(_ v: Bool) { failLoad = v }
            func setFailStoreOnCall(_ v: Int?) { failStoreOnCall = v }
        }

        actor RejectAfterInitialStore: ProviderConfigurationStoring {
            var stored: [EndpointConfiguration]
            var calls = 0
            let rejectOnCall: Int
            init(_ eps: [EndpointConfiguration], rejectOnCall: Int = 2) { self.stored = eps; self.rejectOnCall = rejectOnCall }
            func loadSavedSelection() async -> SavedModelSelection? { nil }
            func loadSavedSelectionResult() async -> PersistedSelectionLoadResult { .init(selection: nil, errorDescription: nil) }
            func saveSelection(_ selection: SavedModelSelection) async throws {}
            func loadEndpoints() async -> [EndpointConfiguration] { stored }
            func loadEndpointsResult() async -> PersistedEndpointsLoadResult { .init(endpoints: stored, errorDescription: nil) }
            func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
                calls += 1
                if calls >= rejectOnCall { throw ModelSwitchController.credentialsRejectedErrorForTesting("rejected") }
                stored = endpoints
            }
        }

        // 1. Unreadable prior key does NOT clear existing Keychain key on non-retryable rejection and surfaces Keychain error.
        let store1 = RejectAfterInitialStore([ep])
        let builder1 = FaultingKeychainBuilder(appleFM)
        let ctrl1 = ModelSwitchController(configurationStore: store1, backendBuilder: builder1)
        _ = await ctrl1.upsertEndpointConfiguration(ep, apiKey: "sk-keep-me", readinessController: readiness)
        await builder1.setFailLoad(true)
        var edited = ep; edited.displayName = "Rejected Edit"
        let out1 = await ctrl1.upsertEndpointConfiguration(edited, apiKey: "sk-new-rejected", readinessController: readiness)
        let cleared1 = await builder1.cleared
        XCTAssertTrue(cleared1.isEmpty, "Unreadable prior key must never trigger clearAPIKey")
        let err1 = await ctrl1.lastKeychainErrorDescription
        XCTAssertNotNil(err1)
        XCTAssertEqual(out1.endpoints.first?.displayName, "API Ep")

        // 2. Rollback storeAPIKey failure surfaces explicit Keychain error instead of swallowing it.
        let store2 = RejectAfterInitialStore([ep])
        let builder2 = FaultingKeychainBuilder(appleFM)
        let ctrl2 = ModelSwitchController(configurationStore: store2, backendBuilder: builder2)
        _ = await ctrl2.upsertEndpointConfiguration(ep, apiKey: "sk-initial", readinessController: readiness)
        await builder2.setFailStoreOnCall(3) // 1=initial, 2=rejected edit, 3=rollback
        var edited2 = ep; edited2.displayName = "Rejected Edit 2"
        _ = await ctrl2.upsertEndpointConfiguration(edited2, apiKey: "sk-bad-2", readinessController: readiness)
        let err2 = await ctrl2.lastKeychainErrorDescription
        XCTAssertNotNil(err2)

        // 3. A2-1: Unloaded deferred key flush when merged == loadedEndpoints skips save and does NOT leave rollback pending for an unrelated rejected save.
        actor FailFirstLoadThenRejectSaveStore: ProviderConfigurationStoring {
            let persisted: [EndpointConfiguration]
            var loadCalls = 0
            var saveCalls = 0
            init(_ eps: [EndpointConfiguration]) { self.persisted = eps }
            func loadSavedSelection() async -> SavedModelSelection? { nil }
            func loadSavedSelectionResult() async -> PersistedSelectionLoadResult { .init(selection: nil, errorDescription: nil) }
            func saveSelection(_ selection: SavedModelSelection) async throws {}
            func loadEndpoints() async -> [EndpointConfiguration] { persisted }
            func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
                loadCalls += 1
                if loadCalls == 1 {
                    return .init(endpoints: [], errorDescription: "temp load error")
                }
                return .init(endpoints: persisted, errorDescription: nil)
            }
            func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
                saveCalls += 1
                throw ModelSwitchController.credentialsRejectedErrorForTesting("rejected")
            }
        }
        let ep2 = EndpointConfiguration(
            displayName: "Second Ep", preset: .openAICompatibleCustom,
            baseURLString: "https://other.example.test/v1", apiStyle: .responses, modelIdentifier: "gpt-4.1"
        )
        let deferredStore = FailFirstLoadThenRejectSaveStore([ep])
        let builder3 = FaultingKeychainBuilder(appleFM)
        _ = try await builder3.storeAPIKey("sk-old-ep1", for: try XCTUnwrap(URL(string: ep.baseURLString)))
        let ctrl3 = ModelSwitchController(configurationStore: deferredStore, backendBuilder: builder3)
        // Step A: initial load fails with empty key clear -> deferred key op queued, Keychain still holds prior key.
        _ = await ctrl3.upsertEndpointConfiguration(ep, apiKey: "", readinessController: readiness)
        let keyWhileUnloaded = await builder3.keys[origin]
        XCTAssertEqual(keyWhileUnloaded, "sk-old-ep1")
        // Step B: reload succeeds with merged == loadedEndpoints -> deferred clear flushes, save skipped.
        _ = await ctrl3.loadPersistedEndpointsSnapshot(readinessController: readiness)
        let keyAfterDeferred = await builder3.keys[origin]
        XCTAssertNil(keyAfterDeferred)
        let savesBeforeUnrelated = await deferredStore.saveCalls
        XCTAssertEqual(savesBeforeUnrelated, 0)
        // Step C: unrelated second endpoint save rejects non-retryably -> ep1's committed deferred clear MUST NOT resurrect sk-old-ep1.
        _ = await ctrl3.upsertEndpointConfiguration(ep2, apiKey: "sk-ep2-rejected", readinessController: readiness)
        let savesAfterUnrelated = await deferredStore.saveCalls
        XCTAssertEqual(savesAfterUnrelated, 1)
        let keyAfterUnrelatedReject = await builder3.keys[origin]
        XCTAssertNil(keyAfterUnrelatedReject)
    }
}
