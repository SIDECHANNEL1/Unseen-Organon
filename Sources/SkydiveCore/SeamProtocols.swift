import CoreGraphics
import Foundation

// MARK: - System & Degraded-State Test Seams

public protocol AvailabilityProviding: Sendable {
    /// Returns runtime contextSize (normalising <= 0 to nil) when .available, or the unavailable reason.
    func currentAppleFMAvailability() -> Result<Int?, ModelUnavailableReason>
}

public protocol PermissionChecking: Sendable {
    func isGranted(_ kind: PermissionKind) -> Bool
    func requestSystemPermission(_ kind: PermissionKind) -> Bool
    func hasAudioInputDevice() -> Bool
    func openSystemSettings(for target: SettingsNavigationTarget)
    func microphoneAuthorizationState() -> MicrophoneAuthorizationState
    func requestMicrophoneAccessIfNeeded() async -> Bool
}

public extension PermissionChecking {
    func requestSystemPermission(_ kind: PermissionKind) -> Bool {
        isGranted(kind)
    }

    func microphoneAuthorizationState() -> MicrophoneAuthorizationState {
        isGranted(.microphone) ? .authorized : .denied
    }

    func requestMicrophoneAccessIfNeeded() async -> Bool {
        isGranted(.microphone)
    }
}

public protocol SpeechAssetManaging: Sendable {
    func supportedLocales() async -> Set<String>
    func installedLocales() async -> Set<String>
    func requestInstall(locale: String) async throws
    func requestInstallWithProgress(
        locale: String,
        onProgress: @escaping @Sendable (SpeechLocaleInstallProgress) -> Void
    ) async throws
}

public extension SpeechAssetManaging {
    func requestInstallWithProgress(
        locale: String,
        onProgress: @escaping @Sendable (SpeechLocaleInstallProgress) -> Void
    ) async throws {
        try await requestInstall(locale: locale)
    }
}

// MARK: - M3 Voice, Local TTS, Custom Instructions & Running-Application Seams

public protocol SpeechInputControlling: Sendable {
    var events: AsyncStream<SpeechInputEvent> { get }
    func captureMode() async -> SpeechInputCaptureMode
    func setCaptureMode(_ mode: SpeechInputCaptureMode) async
    /// Monotonic counter of hardware microphone chunks delivered by `AudioMicrophoneCapturing` (must stay `0` in `.pcmEvaluationOnly`).
    func liveMicrophoneChunkCount() async -> UInt64
    func isListening() async -> Bool
    func startListening(localeIdentifier: String) async throws
    /// Non-zero `listeningSessionID` values are strictly monotonic explicit session generations; if
    /// `listeningSessionID` is `<=` any previously accepted or cancelled explicit session ID,
    /// `startListening` returns `false` without starting capture or disturbing an active session.
    /// It also returns `false` if invalidated mid-startup before committing.
    ///
    /// `listeningSessionID == 0` starts an anonymous session whose cutoff floor is the current
    /// cancellation watermark at start time (`activeAnonymousCutoffFloor`); it does NOT advance the
    /// explicit session ID watermark/accepted counter, never overflows at `UInt64.max`, is protected
    /// from duplicate `stopListening(cancellingSessionIDsUpTo: w)` where `w <= floor`, is stopped by
    /// strictly newer `w > floor` or unconditional `stopListening()`, and is never matched by
    /// `stopListening(ifMatchingSessionID:)`.
    ///
    /// Event tagging contract:
    /// - Events emitted by an explicit session (`listeningSessionID > 0`) MUST stamp
    ///   `listeningSessionID == Optional(sessionID)` (`> 0`).
    /// - Events emitted by an anonymous (`listeningSessionID == 0`) or unstarted session MUST stamp
    ///   `listeningSessionID == Optional(0)` (never a synthesized non-zero counter that could collide
    ///   with explicit IDs, and never `nil`).
    @discardableResult
    func startListening(localeIdentifier: String, listeningSessionID: UInt64) async throws -> Bool
    func stopListening() async
    func stopListening(ifMatchingSessionID sessionID: UInt64) async
    func stopListening(cancellingSessionIDsUpTo maxSessionID: UInt64) async
    /// Synchronously advances the session cancellation watermark without hopping onto the service actor,
    /// so any in-flight `startListening` suspended inside prewarm/locale setup observes invalidation
    /// immediately before touching hardware microphone capture.
    nonisolated func invalidateListeningSessionsSynchronously(upTo maxSessionID: UInt64)
    func setMicrophoneMuted(_ isMuted: Bool) async
    func feedPCMChunks(_ request: PCMChunkFeedRequest) async throws -> SpeechFeedSummary
}

public extension SpeechInputControlling {
    func startListening(localeIdentifier: String) async throws {
        _ = try await startListening(localeIdentifier: localeIdentifier, listeningSessionID: 0)
    }

    nonisolated func invalidateListeningSessionsSynchronously(upTo maxSessionID: UInt64) {}
}

public protocol SpeechOutputControlling: Sendable {
    func isSpeaking() async -> Bool
    func configurePreferences(voiceIdentifier: String?, normalizedRate: Float, isMuted: Bool) async
    @discardableResult
    func speak(_ request: TTSUtteranceRequest, abortToken: AbortToken) async -> TTSPlaybackOutcome
    /// Cuts off active speech immediately (`stopSpeaking(at: .immediate)`) and returns measured cutoff latency in ns.
    @discardableResult
    func stopSpeakingImmediately() async -> UInt64
    /// Cuts off active speech only if its utterance ID matches, returning measured cutoff latency in ns (or `0` on mismatch).
    @discardableResult
    func stopSpeakingImmediately(matchingUtteranceID utteranceID: UUID) async -> UInt64
    func lastCutoffLatencyNanoseconds() async -> UInt64?
    func activeConfirmedPlaybackID() async -> UInt64?
    func cutoffRecord(forPlaybackID playbackID: UInt64) async -> TTSPlaybackCutoffRecord?
}

public extension SpeechOutputControlling {
    func activeConfirmedPlaybackID() async -> UInt64? { nil }
    func cutoffRecord(forPlaybackID playbackID: UInt64) async -> TTSPlaybackCutoffRecord? { nil }
}

public struct CustomInstructionStoreSnapshot: Sendable, Equatable {
    public var rules: [CustomInstructionRule]
    public var loadError: CustomInstructionValidationError?
    public var hardTokenCap: Int
    public var loadSucceededCleanly: Bool

    public init(
        rules: [CustomInstructionRule],
        loadError: CustomInstructionValidationError? = nil,
        hardTokenCap: Int = CustomInstructionRule.hardTokenBudgetCap,
        loadSucceededCleanly: Bool? = nil
    ) {
        self.rules = rules
        self.loadError = loadError
        self.hardTokenCap = max(0, hardTokenCap)
        self.loadSucceededCleanly = loadSucceededCleanly ?? (loadError == nil)
    }
}

public protocol CustomInstructionStoring: Sendable {
    /// Returns a point-in-time atomic snapshot of persisted rules, load error state, and the store's
    /// configured hard token cap captured within a single actor turn. Custom and production stores
    /// must implement this requirement directly rather than relying on the extension default.
    func loadSnapshot() async -> CustomInstructionStoreSnapshot
    func loadRules() async throws -> [CustomInstructionRule]
    func lastLoadError() async -> CustomInstructionValidationError?
    func currentBudget() async throws -> CustomInstructionBudgetSnapshot
    @discardableResult
    func createRule(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String,
        isEnabled: Bool
    ) async throws -> CustomInstructionRule
    @discardableResult
    func updateRule(_ updated: CustomInstructionRule) async throws -> CustomInstructionRule
    func deleteRule(id: UUID) async throws
    func reorderRules(orderedIDs: [UUID]) async throws -> [CustomInstructionRule]
    @discardableResult
    func setRuleEnabled(id: UUID, isEnabled: Bool) async throws -> CustomInstructionRule
    func resolveActivePromptRules(
        frontmostBundleID: String?,
        targetBundleIDsInUtterance: Set<String>
    ) async throws -> [CustomInstructionRule]
}

/// Compatibility fallback only: performs two separate async calls (`loadRules()` then
/// `lastLoadError()`) and falls back to `CustomInstructionRule.hardTokenBudgetCap`, so the result
/// is not guaranteed to be atomic across concurrent mutations and drops any custom store cap.
/// Custom and production stores MUST implement `loadSnapshot()` atomically in a single actor turn.
public extension CustomInstructionStoring {
    func loadSnapshot() async -> CustomInstructionStoreSnapshot {
        do {
            let loadedRules = try await loadRules()
            let loadError = await lastLoadError()
            if let loadError {
                return CustomInstructionStoreSnapshot(
                    rules: [],
                    loadError: loadError,
                    hardTokenCap: CustomInstructionRule.hardTokenBudgetCap,
                    loadSucceededCleanly: false
                )
            }
            return CustomInstructionStoreSnapshot(
                rules: loadedRules,
                loadError: nil,
                hardTokenCap: CustomInstructionRule.hardTokenBudgetCap,
                loadSucceededCleanly: true
            )
        } catch let validationError as CustomInstructionValidationError {
            let loadError = await lastLoadError() ?? validationError
            return CustomInstructionStoreSnapshot(
                rules: [],
                loadError: loadError,
                hardTokenCap: CustomInstructionRule.hardTokenBudgetCap,
                loadSucceededCleanly: false
            )
        } catch {
            let loadError = await lastLoadError()
                ?? .storageFailure("Failed to load custom instructions.")
            return CustomInstructionStoreSnapshot(
                rules: [],
                loadError: loadError,
                hardTokenCap: CustomInstructionRule.hardTokenBudgetCap,
                loadSucceededCleanly: false
            )
        }
    }
}

public protocol RunningApplicationResolving: Sendable {
    func runningRegularApplications() -> [RunningApplicationDescriptor]
}

// MARK: - Perception, Screen Capture, AX & Motor Seams

public protocol PerceptionCapturing: Sendable {
    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot
}

public protocol ScreenCapturing: Sendable {
    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async
    func currentSamplingMode() async -> CaptureStreamSamplingMode
    func latestStreamLumaGrid() async -> LumaGrid64x36?
    func captureROIPNG(
        scope: ROICropScope,
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?,
        cropID: String,
        pixelScaleOverride: Double?
    ) async -> (crop: CropTransform, pngData: Data, lumaGrid: LumaGrid64x36, metadata: CapturedFrameMetadata)?
}

public extension ScreenCapturing {
    func captureROIPNG(
        scope: ROICropScope,
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?,
        cropID: String
    ) async -> (crop: CropTransform, pngData: Data, lumaGrid: LumaGrid64x36, metadata: CapturedFrameMetadata)? {
        await captureROIPNG(
            scope: scope,
            preferredWindowID: preferredWindowID,
            preferredWindowBoundsQuartzPt: preferredWindowBoundsQuartzPt,
            cropID: cropID,
            pixelScaleOverride: nil
        )
    }
}

public protocol MultimodalPerceptionCapturing: PerceptionCapturing {
    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async
    func captureMultimodalSnapshot(_ request: MultimodalCaptureRequest) async -> ObservationSnapshot
    func captureVerificationDigestAndLuma(
        epoch: UInt64,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?
    ) async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?)
}

public struct AXLiveElementState: Sendable, Equatable, Codable {
    public var windowID: UInt32
    public var isFrontmostLayer: Bool
    public var screenRectPt: CGRect // Global top-left Quartz points

    public init(
        windowID: UInt32,
        isFrontmostLayer: Bool,
        screenRectPt: CGRect
    ) {
        self.windowID = windowID
        self.isFrontmostLayer = isFrontmostLayer
        self.screenRectPt = screenRectPt
    }
}

public struct AXLiveWindowState: Sendable, Equatable, Codable {
    public var windowID: UInt32
    public var ownerPID: Int32
    public var isFrontmostLayer: Bool
    public var boundsQuartzPt: CGRect

    public init(
        windowID: UInt32,
        ownerPID: Int32,
        isFrontmostLayer: Bool,
        boundsQuartzPt: CGRect
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.isFrontmostLayer = isFrontmostLayer
        self.boundsQuartzPt = boundsQuartzPt
    }
}

public protocol AXActionPerforming: Sendable {
    func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState?
    /// REQUIRED in protocol body for dynamic dispatch through `any AXActionPerforming` in ActionExecutor.
    func liveWindowState(windowID: UInt32, ownerPID: Int32) async -> AXLiveWindowState?
    func performPress(epoch: UInt64, candidateID: String) async -> Bool
    func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool
    func focusElement(epoch: UInt64, candidateID: String) async -> Bool
}

public extension AXActionPerforming {
    func liveWindowState(windowID: UInt32, ownerPID: Int32) async -> AXLiveWindowState? { nil }
}

/// Cross-module AXObserver notification waiter seam used by PostActionVerifier and PostActionVerifierTests.
public protocol AXNotificationObserving: Sendable {
    func waitForNotifications(
        pid: Int32,
        notificationNames: [String],
        timeoutNanoseconds: UInt64,
        abortToken: AbortToken
    ) async -> AXObservedNotificationBatch
}

public enum MotorDispatchKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case axPerformPress
    case axSetValue
    case cgCursorEaseMove
    case cgMouseClick
    case cgMouseDoubleClick
    case cgMouseRightClick
    case cgMouseDrag
    case cgScroll
    case cgKeyUnicode
    case cgKeyShortcut
    case activateApp
}

public struct MotorDispatchRecord: Sendable, Equatable, Hashable, Codable {
    public var stepIndex: Int
    public var kind: MotorDispatchKind
    public var emittedAtContinuousTicks: UInt64

    public init(
        stepIndex: Int,
        kind: MotorDispatchKind,
        emittedAtContinuousTicks: UInt64
    ) {
        self.stepIndex = stepIndex
        self.kind = kind
        self.emittedAtContinuousTicks = emittedAtContinuousTicks
    }
}

public enum MotorOutcome: Sendable, Equatable, Codable {
    case executed(MotorDispatchRecord)
    case droppedStaleEpochOrDrift
    case aborted(AbortTriggerBranch?)
    case targetUnresolvable
    case failed(String)
}

public struct MotorTargetContext: Sendable, Equatable, Codable {
    public var roiCrop: CropTransform?
    public var snapshotWindowID: UInt32?
    public var snapshotWindowOwnerPID: Int32?
    public var snapshotWindowBoundsQuartzPt: CGRect?
    public var dragDestinationCandidate: CandidateElement?

    public init(
        roiCrop: CropTransform? = nil,
        snapshotWindowID: UInt32? = nil,
        snapshotWindowOwnerPID: Int32? = nil,
        snapshotWindowBoundsQuartzPt: CGRect? = nil,
        dragDestinationCandidate: CandidateElement? = nil
    ) {
        self.roiCrop = roiCrop
        self.snapshotWindowID = snapshotWindowID
        self.snapshotWindowOwnerPID = snapshotWindowOwnerPID
        self.snapshotWindowBoundsQuartzPt = snapshotWindowBoundsQuartzPt
        self.dragDestinationCandidate = dragDestinationCandidate
    }

    public static let empty = MotorTargetContext()
}

public protocol MotorExecuting: Sendable {
    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome
    /// REQUIRED in protocol body for dynamic dispatch through `any MotorExecuting` in SessionCoordinator.
    func executeResolved(
        action: ActionSpec,
        candidate: CandidateElement?,
        targetContext: MotorTargetContext,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome
    func setComposerMotorHold(_ isHeld: Bool) async
    func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?],
        snapshotEpoch: UInt64,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken,
        onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
    ) async -> [MotorDispatchRecord]
    func drainDispatchLog() async -> [MotorDispatchRecord]
}

public extension MotorExecuting {
    func executeResolved(
        action: ActionSpec,
        candidate: CandidateElement?,
        targetContext: MotorTargetContext,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        await execute(
            action: action,
            candidate: candidate,
            snapshotEpoch: snapshotEpoch,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            abortToken: abortToken
        )
    }
}

public protocol PostActionVerifying: Sendable {
    func verifyPostAction(
        preActionAXDigest: AXSnapshotDigest,
        preActionLumaGrid: LumaGrid64x36?,
        targetPID: Int32?,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?,
        priorConsecutiveZeroDeltaStrikes: Int,
        abortToken: AbortToken,
        samplePostState: @escaping @Sendable () async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?)
    ) async -> PostActionVerificationOutcome
}

public struct ExplicitStopCutoffResult: Sendable, Equatable {
    public let event: AbortEvent
    public let previousHardStopAbortEpoch: UInt64

    public init(
        event: AbortEvent,
        previousHardStopAbortEpoch: UInt64
    ) {
        self.event = event
        self.previousHardStopAbortEpoch = previousHardStopAbortEpoch
    }
}

public protocol AbortControlling: Sendable {
    var syntheticEventNonce: UInt64 { get }
    var events: AsyncStream<AbortEvent> { get }
    func start() throws
    func stop()
    func currentEpoch() -> UInt64
    func issueToken(isSessionActing: Bool) -> AbortToken
    func setActingState(_ isActing: Bool)
    func triggerExplicitStop(branch: AbortTriggerBranch) -> AbortEvent
    @discardableResult
    func triggerExplicitStopWithPreEpoch(branch: AbortTriggerBranch) -> ExplicitStopCutoffResult
    func updateOwnSurfaces(_ snapshot: OwnSurfaceSnapshot)
    @discardableResult
    func bumpEpochSilently() -> UInt64
    func latestExternalAbortEpoch() -> UInt64
    func latestHardStopAbortEpoch() -> UInt64
    var broadcastsOnSilentEpochBump: Bool { get }
}

public extension AbortControlling {
    var broadcastsOnSilentEpochBump: Bool { true }

    @discardableResult
    func bumpEpochSilently() -> UInt64 {
        triggerExplicitStop(branch: .ownSurfaceHUDStop).newEpoch
    }

    func latestExternalAbortEpoch() -> UInt64 {
        currentEpoch()
    }

    func latestHardStopAbortEpoch() -> UInt64 {
        0
    }
}

// MARK: - Provider Service Seams (decouples WS-5/WS-9 from WS-3/WS-8)

public struct BudgetedTurnPrompt: Sendable, Equatable, Codable {
    public var payload: PromptPayload
    public var estimatedInputTokens: Int
    public var maxResponseTokens: Int
    public var includedCandidateCount: Int

    public init(
        payload: PromptPayload,
        estimatedInputTokens: Int,
        maxResponseTokens: Int,
        includedCandidateCount: Int
    ) {
        self.payload = payload
        self.estimatedInputTokens = estimatedInputTokens
        self.maxResponseTokens = maxResponseTokens
        self.includedCandidateCount = includedCandidateCount
    }
}

public protocol ContextBudgeting: Sendable {
    func buildTurnPrompt(
        snapshot: ObservationSnapshot,
        userUtterance: String,
        activeCustomRules: [String],
        stepHistorySummary: [String],
        capabilities: CapabilityDescriptor,
        isAppleFM: Bool,
        tokenCounter: @Sendable (PromptPayload) async -> Int
    ) async -> BudgetedTurnPrompt
}

public struct PersistedEndpointsLoadResult: Sendable, Equatable {
    public var endpoints: [EndpointConfiguration]
    public var errorDescription: String?

    public init(
        endpoints: [EndpointConfiguration],
        errorDescription: String? = nil
    ) {
        self.endpoints = endpoints
        self.errorDescription = errorDescription
    }
}

public struct PersistedSelectionLoadResult: Sendable, Equatable {
    public var selection: SavedModelSelection?
    public var errorDescription: String?

    public init(
        selection: SavedModelSelection?,
        errorDescription: String? = nil
    ) {
        self.selection = selection
        self.errorDescription = errorDescription
    }
}

public protocol ProviderConfigurationStoring: Sendable {
    func loadSavedSelection() async -> SavedModelSelection? // nil on first launch -> Apple FM default
    func saveSelection(_ selection: SavedModelSelection) async throws
    func loadEndpoints() async -> [EndpointConfiguration]
    func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws
    func lastLoadErrorDescription() async -> String?
    func loadEndpointsResult() async -> PersistedEndpointsLoadResult
    func loadSavedSelectionResult() async -> PersistedSelectionLoadResult
}

public extension ProviderConfigurationStoring {
    func lastLoadErrorDescription() async -> String? {
        nil
    }
}

public protocol OllamaLocalityClassifying: Sendable {
    func classify(baseURL: URL, modelTag: String) async -> OllamaLocalityStatus
}

public struct OllamaRouteDescriptor: Sendable, Equatable, Hashable {
    public let preset: EndpointPreset
    public let baseURLString: String
    public let canonicalOrigin: CanonicalOrigin?
    public let modelIdentifier: String
    public let apiStyle: OpenAIAPIStyle

    public init(
        preset: EndpointPreset,
        baseURLString: String,
        canonicalOrigin: CanonicalOrigin?,
        modelIdentifier: String,
        apiStyle: OpenAIAPIStyle = .responses
    ) {
        self.preset = preset
        self.baseURLString = baseURLString
        self.canonicalOrigin = canonicalOrigin
        self.modelIdentifier = modelIdentifier
        self.apiStyle = apiStyle
    }

    public init(endpoint: EndpointConfiguration) {
        self.preset = endpoint.preset
        self.baseURLString = endpoint.baseURLString
        self.canonicalOrigin = endpoint.canonicalOrigin
        self.modelIdentifier = endpoint.modelIdentifier
        self.apiStyle = endpoint.apiStyle
    }
}

public protocol OllamaLocalitySynchronizing: Sendable {
    func ollamaRouteDescriptor() async -> OllamaRouteDescriptor?
    func currentOllamaLocalityStatus() async -> OllamaLocalityStatus?
    @discardableResult
    func synchronizeOllamaLocalityStatus(
        _ status: OllamaLocalityStatus,
        expectedRoute: OllamaRouteDescriptor,
        observationSequence: UInt64
    ) async -> Bool
}

public protocol AbortAwareReadinessProbing: Sendable {
    func probeReadiness(abortToken: AbortToken) async -> BackendReadiness
}

public protocol ConnectionCapabilityProbing: Sendable {
    func probe(configuration: EndpointConfiguration, abortToken: AbortToken) async -> ConnectionProbeResult
    func probe(configuration: EndpointConfiguration, abortToken: AbortToken, allowVertexADCCredentialRead: Bool) async -> ConnectionProbeResult
}

extension ConnectionCapabilityProbing {
    public func probe(configuration: EndpointConfiguration, abortToken: AbortToken, allowVertexADCCredentialRead: Bool) async -> ConnectionProbeResult {
        await probe(configuration: configuration, abortToken: abortToken)
    }
}

public struct BuiltModelBackend: Sendable {
    public let backend: any ModelBackend
    public let classifiedOllamaLocality: OllamaLocalityStatus?
    public let classifiedOllamaRoute: OllamaRouteDescriptor?

    public init(
        backend: any ModelBackend,
        classifiedOllamaLocality: OllamaLocalityStatus? = nil,
        classifiedOllamaRoute: OllamaRouteDescriptor? = nil
    ) {
        self.backend = backend
        self.classifiedOllamaLocality = classifiedOllamaLocality
        self.classifiedOllamaRoute = classifiedOllamaRoute
    }
}

public protocol ModelBackendBuilding: Sendable {
    func makeBackend(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> any ModelBackend
    func makeBackendResult(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> BuiltModelBackend
    func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode
    func clearAPIKey(for originURL: URL) async throws
    func currentKeychainMode() async -> KeychainPersistenceMode
}

public extension ModelBackendBuilding {
    func makeBackendResult(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> BuiltModelBackend {
        let backend = try await makeBackend(for: selection, endpoints: endpoints)
        return BuiltModelBackend(
            backend: backend,
            classifiedOllamaLocality: nil,
            classifiedOllamaRoute: nil
        )
    }
}

// MARK: - Overlay & UI Projection Bridges

@MainActor
public protocol OverlayPresenting: AnyObject {
    var activeAnnotations: [ResolvedAnnotationItem] { get }
    var overlayWindowIDs: Set<UInt32> { get }
    var onUserDismissedAnnotation: ((String, [ResolvedAnnotationItem]) -> Void)? { get set }
    var speculativePreviewRing: SpeculativePreviewRing? { get }
    func present(
        annotations: [AnnotationSpec],
        against snapshot: ObservationSnapshot,
        appearanceMode: AppearanceMode
    ) -> [ResolvedAnnotationItem]
    func dismissAnnotation(id: String)
    func clearAll()
    @discardableResult
    func setSpeculativePreview(
        _ target: SpeculativePreviewTarget?,
        appearanceMode: AppearanceMode
    ) -> SpeculativePreviewRing?
}

@MainActor
public extension OverlayPresenting {
    var speculativePreviewRing: SpeculativePreviewRing? { nil }

    @discardableResult
    func setSpeculativePreview(
        _ target: SpeculativePreviewTarget?,
        appearanceMode: AppearanceMode
    ) -> SpeculativePreviewRing? {
        nil
    }
}

@MainActor
public protocol SessionCoordinating: AnyObject {
    // M1a HUD, Composer, Provenance & Turn Inspector state
    var sessionState: SessionState { get }
    var statePresentation: SessionStatePresentation { get }
    var inputModality: InputModality { get }
    var actionSpeedProfile: ActionSpeedProfile { get }
    var provenanceBadge: ProvenanceBadge { get }
    var transcriptEntries: [TranscriptEntry] { get }
    var turnInspectorEntries: [TurnInspectorEntry] { get }
    var isTurnInspectorPresented: Bool { get set }
    var hasActiveOverlays: Bool { get } // false in M1
    var activeAnnotations: [ResolvedAnnotationItem] { get }

    // M1b Onboarding, Readiness & 4-Tab Settings state
    var hasCompletedInitialOnboarding: Bool { get }
    var permissionStatuses: [PermissionKind: Bool] { get }
    var supportedSpeechLocales: Set<String> { get }
    var installedSpeechLocales: Set<String> { get }
    var selectedSpeechLocale: String { get }
    var hasAudioInputDevice: Bool { get }
    var savedModelSelection: SavedModelSelection { get }
    var endpointConfigurations: [EndpointConfiguration] { get }
    var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] { get }
    var latestConnectionProbeResults: [UUID: ConnectionProbeResult] { get }
    var keychainPersistenceMode: KeychainPersistenceMode { get }
    var lastQuotaOrLimitNotice: String? { get }
    var summonShortcut: KeyboardShortcutSpec { get }
    var initialInputModalityPreference: InputModality { get }
    var ttsVoiceIdentifier: String? { get }
    var ttsRate: Float { get }
    var isTTSMuted: Bool { get }
    var appearanceMode: AppearanceMode { get }
    var hudSnapCorner: HUDSnapCorner { get }
    var isEvalJSONLLoggingEnabled: Bool { get }
    var onOpenSettingsTab: ((SettingsTabID) -> Void)? { get set }

    // M3 Voice, Speculation, Local TTS & Custom Instructions state
    var microphoneAuthorizationState: MicrophoneAuthorizationState { get }
    var isMicMuted: Bool { get }
    var isTTSSpeaking: Bool { get }
    var lastAudioDiagnosticNotice: String? { get }
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] { get }
    var activeSpeculativePreviewRing: SpeculativePreviewRing? { get }
    var customInstructionRules: [CustomInstructionRule] { get }
    var customInstructionBudget: CustomInstructionBudgetSnapshot { get }
    var customInstructionValidationMessage: String? { get }
    var planRevision: UInt64 { get }
    var stalePostCorrectionActionCount: Int { get }

    // M1a & M2 Commands
    func submitUserText(_ text: String)
    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool)
    func toggleInputModality()
    func setMicMuted(_ muted: Bool)
    func setActionSpeedProfile(_ profile: ActionSpeedProfile)
    func stopSession()
    func resumeSession()
    func resumeTaskOnlyMuted()
    func clearAnnotations()
    func dismissAnnotation(id: String)
    func handleInlineControl(_ control: InlineControlID)

    // M1b Commands
    func refreshSystemReadiness()
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget)
    func requestSpeechPackInstall(locale: String)
    func startWithTextOnly()
    func selectModel(_ selection: SavedModelSelection)
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?)
    func ensurePresetEndpointConfiguredIfAbsent(_ config: EndpointConfiguration)
    func updateEndpointCapabilityOverrides(
        for endpointID: UUID,
        fallbackConfiguration: EndpointConfiguration,
        visionOverride: Bool?,
        structuredJSONOverride: Bool?
    )
    func acknowledgeExternalRoute(for endpointID: UUID)
    func acknowledgeExternalRoute(
        for endpointID: UUID,
        expectedRoute: OllamaRouteDescriptor?
    )
    func testConnectionAndCapabilities(for endpointID: UUID)
    func setSummonShortcut(_ shortcut: KeyboardShortcutSpec)
    func setInitialInputModalityPreference(_ modality: InputModality)
    func setSelectedSpeechLocale(_ locale: String)
    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool)
    func setAppearanceMode(_ mode: AppearanceMode)
    func setHUDSnapCorner(_ corner: HUDSnapCorner)
    func clearTurnInspector()
    func setEvalJSONLLoggingEnabled(_ enabled: Bool)

    // M3 Commands & Evaluation Seams
    @discardableResult
    func requestMicrophonePermissionIfNotDetermined() async -> Bool
    func createCustomInstruction(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String,
        isEnabled: Bool
    )
    func updateCustomInstruction(_ rule: CustomInstructionRule)
    func deleteCustomInstruction(id: UUID)
    func reorderCustomInstructions(orderedIDs: [UUID])
    func setCustomInstructionEnabled(id: UUID, isEnabled: Bool)
    func dismissCustomInstructionValidationMessage()
    func activateVoiceListeningForEvaluation() async
    func activateTextModeForEvaluation() async
    func setSpeechAssetManagerOverrideForTesting(_ override: (any SpeechAssetManaging)?) async
    func flushPendingCoordinatorCommands() async
}

@MainActor
public extension SessionCoordinating {
    var statePresentation: SessionStatePresentation {
        SessionStatePresentation.resolve(for: sessionState, modality: inputModality)
    }

    var activeAnnotations: [ResolvedAnnotationItem] { [] }
    func dismissAnnotation(id: String) {}
    func ensurePresetEndpointConfiguredIfAbsent(_ config: EndpointConfiguration) {
        guard !endpointConfigurations.contains(where: { $0.id == config.id }) else { return }
        var sanitized = config
        if sanitized.preset == .ollama { sanitized.externalRouteAcknowledged = false }
        upsertEndpointConfiguration(sanitized, apiKey: nil)
    }

    func updateEndpointCapabilityOverrides(
        for endpointID: UUID,
        fallbackConfiguration: EndpointConfiguration,
        visionOverride: Bool?,
        structuredJSONOverride: Bool?
    ) {
        var updated: EndpointConfiguration
        if let existing = endpointConfigurations.first(where: { $0.id == endpointID }) {
            updated = existing
        } else {
            updated = fallbackConfiguration
            updated.id = endpointID
            if updated.preset == .ollama {
                updated.externalRouteAcknowledged = false
            }
        }
        if let visionOverride {
            updated.visionOverride = visionOverride
        }
        if let structuredJSONOverride {
            updated.structuredJSONOverride = structuredJSONOverride
        }
        upsertEndpointConfiguration(updated, apiKey: nil)
    }

    func acknowledgeExternalRoute(
        for endpointID: UUID,
        expectedRoute: OllamaRouteDescriptor?
    ) {
        guard let expectedRoute,
              expectedRoute.canonicalOrigin != nil,
              let current = endpointConfigurations.first(where: { $0.id == endpointID }),
              OllamaRouteDescriptor(endpoint: current) == expectedRoute else {
            return
        }
        acknowledgeExternalRoute(for: endpointID)
    }

    /// Default is intentionally NEVER `.notDetermined` (maps `permissionStatuses[.microphone] ?? true` to `.authorized` / `.denied`)
    /// so read-only M1/M2 test doubles never surface the additive `[ Grant Microphone Access ]` button unexpectedly.
    var microphoneAuthorizationState: MicrophoneAuthorizationState {
        (permissionStatuses[.microphone] ?? true) ? .authorized : .denied
    }
    var isMicMuted: Bool { false }
    var isTTSSpeaking: Bool { false }
    var lastAudioDiagnosticNotice: String? { nil }
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] { [:] }
    var activeSpeculativePreviewRing: SpeculativePreviewRing? { nil }
    var customInstructionRules: [CustomInstructionRule] { [] }
    var customInstructionBudget: CustomInstructionBudgetSnapshot { .empty }
    var customInstructionValidationMessage: String? { nil }
    var planRevision: UInt64 { 0 }
    var stalePostCorrectionActionCount: Int { 0 }

    @discardableResult
    func requestMicrophonePermissionIfNotDetermined() async -> Bool {
        microphoneAuthorizationState == .authorized
    }
    func createCustomInstruction(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String,
        isEnabled: Bool
    ) {}
    func updateCustomInstruction(_ rule: CustomInstructionRule) {}
    func deleteCustomInstruction(id: UUID) {}
    func reorderCustomInstructions(orderedIDs: [UUID]) {}
    func setCustomInstructionEnabled(id: UUID, isEnabled: Bool) {}
    func dismissCustomInstructionValidationMessage() {}
    func activateVoiceListeningForEvaluation() async {}
    func activateTextModeForEvaluation() async {}
    func setSpeechAssetManagerOverrideForTesting(_ override: (any SpeechAssetManaging)?) async {}
    func flushPendingCoordinatorCommands() async {}
}
