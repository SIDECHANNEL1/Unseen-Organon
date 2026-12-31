import Foundation
import SkydiveAudio
import SkydiveCore
import os

// MARK: - Fail-Closed Default Ollama Locality & Connection Probing Fallbacks

/// Fail-closed default classifier used when no HTTP-backed `OllamaLocalityClassifying` instance is injected.
/// Identifies explicit `-cloud` / `:cloud` / `:*-cloud` tags as `.externalOllamaCloud` and treats all other
/// unprobed tags as `.externalUnverifiedRoute` (`DESIGN.md` §3.5.3).
public struct FailClosedOllamaTagClassifier: OllamaLocalityClassifying, Sendable {
    public init() {}

    public func classify(baseURL: URL, modelTag: String) async -> OllamaLocalityStatus {
        let trimmedTag = modelTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTag.isEmpty else {
            return .externalUnverifiedRoute(reason: "Ollama model identifier is empty.")
        }
        if Self.isCloudRoutedOllamaTag(trimmedTag) {
            return .externalOllamaCloud(
                reason: "Model tag '\(trimmedTag)' routes to Ollama Cloud."
            )
        }
        return .externalUnverifiedRoute(
            reason: "Local weight digest for '\(trimmedTag)' at \(baseURL.absoluteString) has not been verified."
        )
    }

    public static func isCloudRoutedOllamaTag(_ modelTag: String) -> Bool {
        let normalized = modelTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            return false
        }
        if normalized.hasSuffix("-cloud") || normalized.hasSuffix(":cloud") {
            return true
        }
        if let colonIndex = normalized.lastIndex(of: ":") {
            let tagPart = normalized[normalized.index(after: colonIndex)...]
            if tagPart == "cloud" || tagPart.hasSuffix("-cloud") {
                return true
            }
        }
        return false
    }
}

/// Fail-closed offline fallback prober used when no live `ConnectionCapabilityProbing` service is injected.
/// Performs zero network calls while surfacing local URL/model validation and Ollama locality classification.
public struct FailClosedConnectionCapabilityProber: ConnectionCapabilityProbing, Sendable {
    private let ollamaClassifier: any OllamaLocalityClassifying

    public init(ollamaClassifier: any OllamaLocalityClassifying = FailClosedOllamaTagClassifier()) {
        self.ollamaClassifier = ollamaClassifier
    }

    public func probe(
        configuration: EndpointConfiguration,
        abortToken: AbortToken
    ) async -> ConnectionProbeResult {
        if abortToken.isAborted {
            return ConnectionProbeResult(
                endpointID: configuration.id,
                reachable: false,
                errorDescription: "Connection probe cancelled."
            )
        }

        if configuration.preset.isCLIRuntimePreset {
            return ConnectionProbeResult(
                endpointID: configuration.id,
                reachable: false,
                detectedAcceptsStillImages: configuration.effectiveAcceptsStillImages,
                detectedStructuredOutput: .jsonSchema,
                ollamaLocality: nil,
                errorDescription: "Live CLI runtime capability prober is not configured."
            )
        }

        let trimmedURL = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuration.canonicalOrigin != nil,
              let parsedURL = URL(string: trimmedURL) else {
            let locality: OllamaLocalityStatus? = (configuration.preset == .ollama)
                ? .externalUnverifiedRoute(reason: "Invalid Ollama base URL.")
                : nil
            return ConnectionProbeResult(
                endpointID: configuration.id,
                reachable: false,
                ollamaLocality: locality,
                errorDescription: "Invalid endpoint base URL."
            )
        }

        let trimmedModel = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            let locality: OllamaLocalityStatus? = (configuration.preset == .ollama)
                ? .externalUnverifiedRoute(reason: "Ollama model identifier is empty.")
                : nil
            return ConnectionProbeResult(
                endpointID: configuration.id,
                reachable: false,
                ollamaLocality: locality,
                errorDescription: "Model identifier is empty."
            )
        }

        let locality: OllamaLocalityStatus?
        if configuration.preset == .ollama {
            locality = await ollamaClassifier.classify(baseURL: parsedURL, modelTag: trimmedModel)
        } else {
            locality = nil
        }

        return ConnectionProbeResult(
            endpointID: configuration.id,
            reachable: false,
            detectedAcceptsStillImages: configuration.effectiveAcceptsStillImages,
            detectedStructuredOutput: (configuration.structuredJSONOverride == false)
                ? .promptValidatedJSON
                : .jsonSchema,
            ollamaLocality: locality,
            errorDescription: "Live HTTP capability prober is not configured."
        )
    }
}

// MARK: - Readiness Snapshot Value Types

public struct PermissionReadinessItem: Sendable, Equatable {
    public var kind: PermissionKind
    public var isGranted: Bool
    public var isRequiredForDesktopControl: Bool
    public var navigationTarget: SettingsNavigationTarget

    public init(kind: PermissionKind, isGranted: Bool) {
        self.kind = kind
        self.isGranted = isGranted
        self.isRequiredForDesktopControl = (kind == .screenRecording || kind == .accessibility)
        self.navigationTarget = .permission(kind)
    }

    public var denialSessionState: SessionState? {
        isGranted ? nil : .paused(.permissionRevoked(kind))
    }

    public func denialPresentation(modality: InputModality = .text) -> SessionStatePresentation? {
        guard let state = denialSessionState else {
            return nil
        }
        return SessionStatePresentation.resolve(for: state, modality: modality)
    }
}

public struct SpeechReadinessSnapshot: Sendable, Equatable {
    public var selectedLocale: String
    public var supportedLocales: Set<String>
    public var installedLocales: Set<String>
    public var isSelectedLocaleSupported: Bool
    public var isSelectedLocaleInstalled: Bool
    public var isMicrophonePermissionGranted: Bool
    public var hasAudioInputDevice: Bool

    public init(
        selectedLocale: String,
        supportedLocales: Set<String>,
        installedLocales: Set<String>,
        isMicrophonePermissionGranted: Bool,
        hasAudioInputDevice: Bool
    ) {
        self.selectedLocale = selectedLocale
        self.supportedLocales = supportedLocales
        self.installedLocales = installedLocales
        self.isSelectedLocaleSupported = SpeechReadinessProbe.containsLocale(
            selectedLocale,
            in: supportedLocales
        )
        self.isSelectedLocaleInstalled = SpeechReadinessProbe.containsLocale(
            selectedLocale,
            in: installedLocales
        )
        self.isMicrophonePermissionGranted = isMicrophonePermissionGranted
        self.hasAudioInputDevice = hasAudioInputDevice
    }

    public var isVoiceReady: Bool {
        isMicrophonePermissionGranted && hasAudioInputDevice && isSelectedLocaleInstalled
    }

    public var voiceBlockingPauseReason: PauseReason? {
        if !isMicrophonePermissionGranted {
            return .permissionRevoked(.microphone)
        }
        if !isSelectedLocaleInstalled {
            return .speechAssetMissing(localeIdentifier: selectedLocale)
        }
        return nil
    }

    public var voiceBlockingSessionState: SessionState? {
        voiceBlockingPauseReason.map(SessionState.paused)
    }
}

public struct OllamaRouteGateEvaluation: Sendable, Equatable {
    public var endpointID: UUID
    public var localityStatus: OllamaLocalityStatus
    public var isAcknowledged: Bool
    public var underlyingBackendReadiness: BackendReadiness?
    public var isFreshLocalityObservation: Bool
    public var localityObservationSequence: UInt64?
    public var backendReadinessObservationSequence: UInt64?
    public var isRouteMismatch: Bool
    public var isBackendIndependentExternalReport: Bool

    public init(
        endpointID: UUID,
        localityStatus: OllamaLocalityStatus,
        isAcknowledged: Bool,
        underlyingBackendReadiness: BackendReadiness? = nil,
        isFreshLocalityObservation: Bool = true,
        localityObservationSequence: UInt64? = nil,
        backendReadinessObservationSequence: UInt64? = nil,
        isRouteMismatch: Bool = false,
        isBackendIndependentExternalReport: Bool = false
    ) {
        self.endpointID = endpointID
        self.localityStatus = localityStatus
        self.isAcknowledged = isAcknowledged
        self.underlyingBackendReadiness = underlyingBackendReadiness
        self.isFreshLocalityObservation = isFreshLocalityObservation
        self.localityObservationSequence = localityObservationSequence
        self.backendReadinessObservationSequence = backendReadinessObservationSequence
        self.isRouteMismatch = isRouteMismatch
        self.isBackendIndependentExternalReport = isBackendIndependentExternalReport
    }

    public var transmitsExternally: Bool {
        !localityStatus.isVerifiedLocal
    }

    public var requiresAcknowledgementBeforeTurn: Bool {
        !localityStatus.isVerifiedLocal && !isAcknowledged
    }

    public var externalHopWarning: String? {
        localityStatus.isVerifiedLocal ? nil : localityStatus.badgeLabel
    }
}

public struct SpeechPackInstallOutcome: Sendable, Equatable {
    public var localeIdentifier: String
    public var supportedLocales: Set<String>
    public var installedLocales: Set<String>
    public var isInstalled: Bool
    public var resultingVoicePauseState: SessionState?
    public var failureReason: String?
    public var latestProgress: SpeechLocaleInstallProgress?

    public init(
        localeIdentifier: String,
        supportedLocales: Set<String>,
        installedLocales: Set<String>,
        isInstalled: Bool,
        resultingVoicePauseState: SessionState?,
        failureReason: String?,
        latestProgress: SpeechLocaleInstallProgress? = nil
    ) {
        self.localeIdentifier = localeIdentifier
        self.supportedLocales = supportedLocales
        self.installedLocales = installedLocales
        self.isInstalled = isInstalled
        self.resultingVoicePauseState = resultingVoicePauseState
        self.failureReason = failureReason
        self.latestProgress = latestProgress
    }
}

public struct SystemReadinessSnapshot: Sendable, Equatable {
    public var permissionStatuses: [PermissionKind: Bool]
    public var permissionItems: [PermissionReadinessItem]
    public var launchDeniedRequiredPermissions: [PermissionKind]
    public var launchDeniedOptionalPermissions: [PermissionKind]
    public var speech: SpeechReadinessSnapshot
    public var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]
    public var activeOllamaGate: OllamaRouteGateEvaluation?
    public var backendReadiness: BackendReadiness
    public var ollamaLocalityObservationSequences: [UUID: UInt64]

    public init(
        permissionStatuses: [PermissionKind: Bool],
        permissionItems: [PermissionReadinessItem],
        launchDeniedRequiredPermissions: [PermissionKind],
        launchDeniedOptionalPermissions: [PermissionKind],
        speech: SpeechReadinessSnapshot,
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        activeOllamaGate: OllamaRouteGateEvaluation?,
        backendReadiness: BackendReadiness,
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:]
    ) {
        self.permissionStatuses = permissionStatuses
        self.permissionItems = permissionItems
        self.launchDeniedRequiredPermissions = launchDeniedRequiredPermissions
        self.launchDeniedOptionalPermissions = launchDeniedOptionalPermissions
        self.speech = speech
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.activeOllamaGate = activeOllamaGate
        self.backendReadiness = backendReadiness
        self.ollamaLocalityObservationSequences = ollamaLocalityObservationSequences
    }

    public var isScreenRecordingGranted: Bool {
        permissionStatuses[.screenRecording] == true
    }

    public var isAccessibilityGranted: Bool {
        permissionStatuses[.accessibility] == true
    }

    public var isInputMonitoringGranted: Bool {
        permissionStatuses[.inputMonitoring] == true
    }

    public var isMicrophoneGranted: Bool {
        permissionStatuses[.microphone] == true
    }

    public var hasAudioInputDevice: Bool {
        speech.hasAudioInputDevice
    }

    public var hasLaunchRequiredPermissionDenial: Bool {
        !launchDeniedRequiredPermissions.isEmpty
    }

    public var requiresExternalRouteAcknowledgement: Bool {
        if case .requiresExternalRouteAcknowledgement = backendReadiness {
            return true
        }
        return activeOllamaGate?.requiresAcknowledgementBeforeTurn == true
    }

    public var blockingBackendSessionState: SessionState? {
        SystemReadinessController.sessionState(for: backendReadiness)
    }

    public func blockingBackendPresentation(modality: InputModality = .text) -> SessionStatePresentation? {
        guard let state = blockingBackendSessionState else {
            return nil
        }
        return SessionStatePresentation.resolve(for: state, modality: modality)
    }

    public func permissionDenialState(for kind: PermissionKind) -> SessionState? {
        (permissionStatuses[kind] == true) ? nil : .paused(.permissionRevoked(kind))
    }

    public func permissionDenialPresentation(
        for kind: PermissionKind,
        modality: InputModality = .text
    ) -> SessionStatePresentation? {
        guard let state = permissionDenialState(for: kind) else {
            return nil
        }
        return SessionStatePresentation.resolve(for: state, modality: modality)
    }

    /// Evaluates pre-action readiness in canonical order:
    /// required TCC permissions (`Screen Recording` when required, then `Accessibility`), followed by backend/Ollama readiness.
    public func preflightExecutionBlockingState(requiresScreenRecording: Bool = false) -> SessionState? {
        if requiresScreenRecording && !isScreenRecordingGranted {
            return .paused(.permissionRevoked(.screenRecording))
        }
        if !isAccessibilityGranted {
            return .paused(.permissionRevoked(.accessibility))
        }
        return blockingBackendSessionState
    }
}

// MARK: - Vertex Selection Abort Registry

/// Shared lock-backed registry synchronizing UI/direct selection intents, Stop barriers,
/// and Vertex AI ADC abort tokens across `SessionUIStore`, `SessionCoordinator`,
/// and `SystemReadinessController`.
public final class VertexSelectionAbortRegistry: Sendable {
    private struct PendingIntent: Sendable {
        let seq: UInt64
        let uiStopGeneration: UInt64?
        let selection: SavedModelSelection
    }

    private struct State: Sendable {
        var activeSourcesByEndpointID: [UUID: [UUID: AbortEpochSource]] = [:]
        var pendingIntents: [PendingIntent] = []
        var committedSelection: SavedModelSelection?
        var nextSeq: UInt64 = 0

        init(committedSelection: SavedModelSelection?) {
            self.committedSelection = committedSelection
        }
    }

    private let stateLock: OSAllocatedUnfairLock<State>

    public init(initialCommittedSelection: SavedModelSelection? = nil) {
        self.stateLock = OSAllocatedUnfairLock<State>(
            initialState: State(committedSelection: initialCommittedSelection)
        )
    }

    private static func effectiveSelection(in state: State) -> SavedModelSelection? {
        state.pendingIntents.last?.selection ?? state.committedSelection
    }

    private static func collectNonMatchingSources(
        in state: State,
        selection: SavedModelSelection
    ) -> (ids: [UUID], sources: [AbortEpochSource]) {
        let selectedID: UUID?
        if case .configuredEndpoint(let id) = selection {
            selectedID = id
        } else {
            selectedID = nil
        }
        var bumpedIDs: [UUID] = []
        var sourcesToBump: [AbortEpochSource] = []
        for (endpointID, sources) in state.activeSourcesByEndpointID where endpointID != selectedID {
            bumpedIDs.append(endpointID)
            sourcesToBump.append(contentsOf: sources.values)
        }
        return (bumpedIDs, sourcesToBump)
    }

    private static func collectNonMatchingForEffectiveSelection(
        in state: State
    ) -> (ids: [UUID], sources: [AbortEpochSource]) {
        guard let effective = effectiveSelection(in: state) else {
            return ([], [])
        }
        return collectNonMatchingSources(in: state, selection: effective)
    }

    @discardableResult
    public func noteUIDesiredSelection(
        _ selection: SavedModelSelection,
        stopGeneration: UInt64
    ) -> UInt64 {
        let (seq, sourcesToBump) = stateLock.withLock { state -> (UInt64, [AbortEpochSource]) in
            state.nextSeq &+= 1
            let seq = state.nextSeq
            state.pendingIntents.append(
                PendingIntent(seq: seq, uiStopGeneration: stopGeneration, selection: selection)
            )
            let nonMatching = Self.collectNonMatchingForEffectiveSelection(in: state)
            return (seq, nonMatching.sources)
        }
        for source in sourcesToBump {
            source.bumpEpoch()
        }
        return seq
    }

    public func discardPendingUIDesiredSelections(beforeStopGeneration minStopGeneration: UInt64) {
        let sourcesToBump = stateLock.withLock { state -> [AbortEpochSource] in
            state.pendingIntents.removeAll { intent in
                guard let uiStopGen = intent.uiStopGeneration else {
                    return false
                }
                return uiStopGen < minStopGeneration
            }
            return Self.collectNonMatchingForEffectiveSelection(in: state).sources
        }
        for source in sourcesToBump {
            source.bumpEpoch()
        }
    }

    @discardableResult
    public func beginDirectSelectionIntent(_ selection: SavedModelSelection) -> UInt64 {
        let (seq, sourcesToBump) = stateLock.withLock { state -> (UInt64, [AbortEpochSource]) in
            state.nextSeq &+= 1
            let seq = state.nextSeq
            state.pendingIntents.append(
                PendingIntent(seq: seq, uiStopGeneration: nil, selection: selection)
            )
            let nonMatching = Self.collectNonMatchingForEffectiveSelection(in: state)
            return (seq, nonMatching.sources)
        }
        for source in sourcesToBump {
            source.bumpEpoch()
        }
        return seq
    }

    public func endSelectionIntent(seq: UInt64) {
        let sourcesToBump = stateLock.withLock { state -> [AbortEpochSource] in
            state.pendingIntents.removeAll { $0.seq == seq }
            return Self.collectNonMatchingForEffectiveSelection(in: state).sources
        }
        for source in sourcesToBump {
            source.bumpEpoch()
        }
    }

    @discardableResult
    public func commitSelection(
        _ selection: SavedModelSelection,
        upToSeq: UInt64? = nil
    ) -> [UUID] {
        let (bumpedIDs, sourcesToBump) = stateLock.withLock { state -> ([UUID], [AbortEpochSource]) in
            state.committedSelection = selection
            if let upToSeq {
                state.pendingIntents.removeAll { $0.seq <= upToSeq }
            }
            return Self.collectNonMatchingForEffectiveSelection(in: state)
        }
        for source in sourcesToBump {
            source.bumpEpoch()
        }
        return bumpedIDs
    }

    public func cancelEndpoint(_ endpointID: UUID) {
        let sourcesToBump = stateLock.withLock { state -> [AbortEpochSource] in
            guard let sources = state.activeSourcesByEndpointID[endpointID] else {
                return []
            }
            return Array(sources.values)
        }
        for source in sourcesToBump {
            source.bumpEpoch()
        }
    }

    @discardableResult
    public func cancelNonMatching(_ selection: SavedModelSelection) -> [UUID] {
        let (bumpedIDs, sourcesToBump) = stateLock.withLock { state -> ([UUID], [AbortEpochSource]) in
            Self.collectNonMatchingSources(in: state, selection: selection)
        }
        for source in sourcesToBump {
            source.bumpEpoch()
        }
        return bumpedIDs
    }

    public func allowsVertexEndpoint(_ endpointID: UUID) -> Bool {
        stateLock.withLock { state in
            guard let effective = Self.effectiveSelection(in: state) else {
                return true
            }
            return effective == .configuredEndpoint(endpointID: endpointID)
        }
    }

    public func acquireToken(
        for endpointID: UUID,
        parentToken: AbortToken? = nil,
        isSessionActing: Bool = false
    ) -> (runID: UUID, token: AbortToken) {
        let runID = UUID()
        let source = AbortEpochSource()
        let vertexToken = source.issueToken(isSessionActing: isSessionActing)
        let shouldBumpImmediately = stateLock.withLock { state -> Bool in
            state.activeSourcesByEndpointID[endpointID, default: [:]][runID] = source
            guard let effective = Self.effectiveSelection(in: state) else {
                return false
            }
            return effective != .configuredEndpoint(endpointID: endpointID)
        }
        if shouldBumpImmediately {
            source.bumpEpoch()
        }
        let effectiveToken = parentToken.map { $0.linked(with: vertexToken) } ?? vertexToken
        return (runID, effectiveToken)
    }

    public func releaseToken(for endpointID: UUID, runID: UUID) {
        stateLock.withLock { state in
            state.activeSourcesByEndpointID[endpointID]?.removeValue(forKey: runID)
            if state.activeSourcesByEndpointID[endpointID]?.isEmpty == true {
                state.activeSourcesByEndpointID.removeValue(forKey: endpointID)
            }
        }
    }
}

// MARK: - SystemReadinessController

private final class LocalityObservationSequenceCounter: Sendable {
    private let lock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    func next() -> UInt64 {
        lock.withLock { current in
            current &+= 1
            return current
        }
    }
}

/// Aggregates macOS TCC status, speech asset installation, Apple FM / configured backend readiness,
/// and fail-closed Ollama external-route acknowledgement gating (`DESIGN.md` §3.5.3, §6.2, §6.3, `M1_PLAN.md` §3.2 WS-9).
public struct SystemReadinessController: Sendable {
    public let permissionMonitor: PermissionMonitor
    public let speechAssets: any SpeechAssetManaging
    public let availabilityProvider: (any AvailabilityProviding)?
    public let ollamaClassifier: any OllamaLocalityClassifying
    private let vertexSelectionRegistry: VertexSelectionAbortRegistry?
    private let localitySequenceCounter: LocalityObservationSequenceCounter
    private let backendReadinessSequenceCounter: OSAllocatedUnfairLock<UInt64>

    public init(
        permissionMonitor: PermissionMonitor = PermissionMonitor(),
        speechAssets: any SpeechAssetManaging = SpeechReadinessProbe(),
        availabilityProvider: (any AvailabilityProviding)? = nil,
        ollamaClassifier: (any OllamaLocalityClassifying)? = nil,
        vertexSelectionRegistry: VertexSelectionAbortRegistry? = nil
    ) {
        self.permissionMonitor = permissionMonitor
        self.speechAssets = speechAssets
        self.availabilityProvider = availabilityProvider
        self.ollamaClassifier = ollamaClassifier ?? FailClosedOllamaTagClassifier()
        self.vertexSelectionRegistry = vertexSelectionRegistry
        self.localitySequenceCounter = LocalityObservationSequenceCounter()
        self.backendReadinessSequenceCounter = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    }

    public func allocateLocalityObservationSequence() -> UInt64 {
        localitySequenceCounter.next()
    }

    public func allocateBackendReadinessObservationSequence() -> UInt64 {
        backendReadinessSequenceCounter.withLock { current in
            current &+= 1
            return current
        }
    }

    public init(
        permissionChecker: any PermissionChecking,
        speechAssets: any SpeechAssetManaging = SpeechReadinessProbe(),
        availabilityProvider: (any AvailabilityProviding)? = nil,
        ollamaClassifier: (any OllamaLocalityClassifying)? = nil,
        vertexSelectionRegistry: VertexSelectionAbortRegistry? = nil
    ) {
        self.init(
            permissionMonitor: PermissionMonitor(checker: permissionChecker),
            speechAssets: speechAssets,
            availabilityProvider: availabilityProvider,
            ollamaClassifier: ollamaClassifier,
            vertexSelectionRegistry: vertexSelectionRegistry
        )
    }

    // MARK: - Full Readiness Evaluation

    public func evaluate(
        backend: any ModelBackend,
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration],
        selectedSpeechLocale: String,
        speechAssetsOverride: (any SpeechAssetManaging)? = nil,
        probeAbortToken: AbortToken = .never
    ) async -> SystemReadinessSnapshot {
        let activeSpeechAssets = speechAssetsOverride ?? speechAssets
        let statuses = permissionMonitor.statuses()
        let hasMicHardware = permissionMonitor.hasAudioInputDevice()
        let supportedLocales = await activeSpeechAssets.supportedLocales()
        let installedLocales = await activeSpeechAssets.installedLocales()

        let items = PermissionKind.allCases.map { kind in
            PermissionReadinessItem(kind: kind, isGranted: statuses[kind] == true)
        }
        let deniedRequired = items
            .filter { $0.isRequiredForDesktopControl && !$0.isGranted }
            .map(\.kind)
        let deniedOptional = items
            .filter { !$0.isRequiredForDesktopControl && !$0.isGranted }
            .map(\.kind)

        let normalizedLocale = Self.normalizedLocaleIdentifier(selectedSpeechLocale)
        let speechSnapshot = SpeechReadinessSnapshot(
            selectedLocale: normalizedLocale,
            supportedLocales: supportedLocales,
            installedLocales: installedLocales,
            isMicrophonePermissionGranted: statuses[.microphone] == true,
            hasAudioInputDevice: hasMicHardware
        )

        var (localityByEndpoint, localitySeqByEndpoint) = await classifyOllamaEndpointsWithSequences(in: endpoints)
        let (effectiveReadiness, activeGate) = await evaluateBackendReadiness(
            backend: backend,
            selection: selection,
            endpoints: endpoints,
            ollamaLocalityStatuses: localityByEndpoint,
            ollamaLocalityObservationSequences: localitySeqByEndpoint,
            probeAbortToken: probeAbortToken
        )
        if let activeGate, activeGate.isFreshLocalityObservation {
            localityByEndpoint[activeGate.endpointID] = activeGate.localityStatus
            if let gateSeq = activeGate.localityObservationSequence {
                localitySeqByEndpoint[activeGate.endpointID] = gateSeq
            }
        }

        return SystemReadinessSnapshot(
            permissionStatuses: statuses,
            permissionItems: items,
            launchDeniedRequiredPermissions: deniedRequired,
            launchDeniedOptionalPermissions: deniedOptional,
            speech: speechSnapshot,
            ollamaLocalityStatuses: localityByEndpoint,
            activeOllamaGate: activeGate,
            backendReadiness: effectiveReadiness,
            ollamaLocalityObservationSequences: localitySeqByEndpoint
        )
    }

    // MARK: - Ollama Locality & External-Route Acknowledgement Gate

    public func classifyOllamaEndpointWithSequence(
        _ endpoint: EndpointConfiguration
    ) async -> (status: OllamaLocalityStatus, sequence: UInt64) {
        let trimmedModel = endpoint.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            let seq = allocateLocalityObservationSequence()
            return (.externalUnverifiedRoute(reason: "Ollama model identifier is empty."), seq)
        }

        let trimmedURL = endpoint.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard endpoint.canonicalOrigin != nil,
              let parsedURL = URL(string: trimmedURL) else {
            let seq = allocateLocalityObservationSequence()
            if FailClosedOllamaTagClassifier.isCloudRoutedOllamaTag(trimmedModel) {
                return (
                    .externalOllamaCloud(
                        reason: "Model tag '\(trimmedModel)' routes to Ollama Cloud."
                    ),
                    seq
                )
            }
            return (.externalUnverifiedRoute(reason: "Invalid Ollama base URL."), seq)
        }

        let seq = allocateLocalityObservationSequence()
        let status = await ollamaClassifier.classify(baseURL: parsedURL, modelTag: trimmedModel)
        return (status, seq)
    }

    public func classifyOllamaEndpoint(_ endpoint: EndpointConfiguration) async -> OllamaLocalityStatus {
        await classifyOllamaEndpointWithSequence(endpoint).status
    }

    public func classifyOllamaEndpointsWithSequences(
        in endpoints: [EndpointConfiguration]
    ) async -> (statuses: [UUID: OllamaLocalityStatus], sequences: [UUID: UInt64]) {
        var statuses: [UUID: OllamaLocalityStatus] = [:]
        var sequences: [UUID: UInt64] = [:]
        for endpoint in endpoints where endpoint.preset == .ollama {
            let classified = await classifyOllamaEndpointWithSequence(endpoint)
            statuses[endpoint.id] = classified.status
            sequences[endpoint.id] = classified.sequence
        }
        return (statuses, sequences)
    }

    public func classifyOllamaEndpoints(
        in endpoints: [EndpointConfiguration]
    ) async -> [UUID: OllamaLocalityStatus] {
        await classifyOllamaEndpointsWithSequences(in: endpoints).statuses
    }

    public func evaluateBackendReadiness(
        backend: any ModelBackend,
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration],
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:],
        probeAbortToken: AbortToken = .never
    ) async -> (readiness: BackendReadiness, activeOllamaGate: OllamaRouteGateEvaluation?) {
        let configuredEndpoint: EndpointConfiguration? = {
            guard case .configuredEndpoint(let endpointID) = selection else {
                return nil
            }
            return endpoints.first(where: { $0.id == endpointID })
        }()
        if case .configuredEndpoint(let endpointID) = selection,
           let syncBackend = backend as? any OllamaLocalitySynchronizing {
            let backendRoute = await syncBackend.ollamaRouteDescriptor()
            if configuredEndpoint?.preset == .ollama || backendRoute?.preset == .ollama {
                let expectedRoute = configuredEndpoint.map { OllamaRouteDescriptor(endpoint: $0) }
                if expectedRoute == nil || backendRoute != expectedRoute {
                    let mismatchLocality = OllamaLocalityStatus.externalUnverifiedRoute(
                        reason: "Active backend route does not match configured Ollama endpoint route."
                    )
                    return (
                        .requiresExternalRouteAcknowledgement(mismatchLocality),
                        OllamaRouteGateEvaluation(
                            endpointID: endpointID,
                            localityStatus: mismatchLocality,
                            isAcknowledged: false,
                            underlyingBackendReadiness: nil,
                            isFreshLocalityObservation: false,
                            localityObservationSequence: nil,
                            isRouteMismatch: true
                        )
                    )
                }
            }
        }
        let matchedOllamaEndpoint: EndpointConfiguration? = {
            guard let endpoint = configuredEndpoint,
                  endpoint.preset == .ollama else {
                return nil
            }
            return endpoint
        }()
        let resolvedOllamaObservation: (
            endpoint: EndpointConfiguration,
            locality: OllamaLocalityStatus,
            usedCachedLocality: Bool,
            observationLocalitySeq: UInt64?
        )?
        if let endpoint = matchedOllamaEndpoint {
            if let cached = ollamaLocalityStatuses[endpoint.id] {
                resolvedOllamaObservation = (
                    endpoint,
                    cached,
                    true,
                    ollamaLocalityObservationSequences[endpoint.id]
                )
            } else {
                let classified = await classifyOllamaEndpointWithSequence(endpoint)
                resolvedOllamaObservation = (endpoint, classified.status, false, classified.sequence)
            }
        } else {
            resolvedOllamaObservation = nil
        }

        let vertexEndpointID: UUID? = {
            if case .configuredEndpoint(let endpointID) = selection {
                if configuredEndpoint?.preset == .geminiVertexADC {
                    return endpointID
                }
                if case .geminiVertex(let backendEndpointID) = backend.id, backendEndpointID == endpointID {
                    return endpointID
                }
            }
            if case .geminiVertex(let backendEndpointID) = backend.id {
                return backendEndpointID
            }
            return nil
        }()
        let vertexTokenRegistration = vertexEndpointID.flatMap { endpointID in
            vertexSelectionRegistry?.acquireToken(for: endpointID, parentToken: probeAbortToken)
        }
        defer {
            if let vertexEndpointID, let vertexTokenRegistration {
                vertexSelectionRegistry?.releaseToken(for: vertexEndpointID, runID: vertexTokenRegistration.runID)
            }
        }
        let effectiveProbeToken = vertexTokenRegistration?.token ?? probeAbortToken

        let probeLocalitySeq: UInt64?
        let initialBackendProbeSeq: UInt64?
        let rawReadiness: BackendReadiness
        if selection == .appleFoundationModels, let availabilityProvider {
            probeLocalitySeq = nil
            switch availabilityProvider.currentAppleFMAvailability() {
            case .failure(let reason):
                initialBackendProbeSeq = nil
                rawReadiness = .unavailable(reason)
            case .success:
                if effectiveProbeToken.isAborted || Task.isCancelled {
                    return (.networkError("Readiness probe cancelled."), nil)
                }
                initialBackendProbeSeq = allocateBackendReadinessObservationSequence()
                if let abortAware = backend as? any AbortAwareReadinessProbing {
                    rawReadiness = await abortAware.probeReadiness(abortToken: effectiveProbeToken)
                } else {
                    rawReadiness = await backend.probeReadiness()
                }
            }
        } else if let ollamaObs = resolvedOllamaObservation {
            if let syncBackend = backend as? any OllamaLocalitySynchronizing {
                let syncSeq = ollamaObs.observationLocalitySeq ?? 0
                let routeMatched = await syncBackend.synchronizeOllamaLocalityStatus(
                    ollamaObs.locality,
                    expectedRoute: OllamaRouteDescriptor(endpoint: ollamaObs.endpoint),
                    observationSequence: syncSeq
                )
                if !routeMatched {
                    let mismatchLocality = OllamaLocalityStatus.externalUnverifiedRoute(
                        reason: "Active backend route does not match configured Ollama endpoint route."
                    )
                    return (
                        .requiresExternalRouteAcknowledgement(mismatchLocality),
                        OllamaRouteGateEvaluation(
                            endpointID: ollamaObs.endpoint.id,
                            localityStatus: mismatchLocality,
                            isAcknowledged: false,
                            underlyingBackendReadiness: nil,
                            isFreshLocalityObservation: false,
                            localityObservationSequence: nil,
                            isRouteMismatch: true
                        )
                    )
                }
                probeLocalitySeq = nil
            } else {
                probeLocalitySeq = allocateLocalityObservationSequence()
            }
            if effectiveProbeToken.isAborted || Task.isCancelled {
                return (.networkError("Readiness probe cancelled."), nil)
            }
            initialBackendProbeSeq = allocateBackendReadinessObservationSequence()
            if let abortAware = backend as? any AbortAwareReadinessProbing {
                rawReadiness = await abortAware.probeReadiness(abortToken: effectiveProbeToken)
            } else {
                rawReadiness = await backend.probeReadiness()
            }
        } else {
            probeLocalitySeq = nil
            if effectiveProbeToken.isAborted || Task.isCancelled {
                return (.networkError("Readiness probe cancelled."), nil)
            }
            initialBackendProbeSeq = allocateBackendReadinessObservationSequence()
            if let abortAware = backend as? any AbortAwareReadinessProbing {
                rawReadiness = await abortAware.probeReadiness(abortToken: effectiveProbeToken)
            } else {
                rawReadiness = await backend.probeReadiness()
            }
        }

        guard let ollamaObs = resolvedOllamaObservation else {
            return (rawReadiness, nil)
        }
        let endpoint = ollamaObs.endpoint
        let endpointID = endpoint.id
        let usedCachedLocality = ollamaObs.usedCachedLocality
        let locality = ollamaObs.locality
        let observationLocalitySeq = ollamaObs.observationLocalitySeq

        let gate = OllamaRouteGateEvaluation(
            endpointID: endpointID,
            localityStatus: locality,
            isAcknowledged: endpoint.externalRouteAcknowledged,
            underlyingBackendReadiness: nil,
            isFreshLocalityObservation: !usedCachedLocality,
            localityObservationSequence: observationLocalitySeq,
            backendReadinessObservationSequence: initialBackendProbeSeq
        )

        switch rawReadiness {
        case .unavailable, .networkError, .authRequired, .quotaOrRateLimited:
            let errorGate = OllamaRouteGateEvaluation(
                endpointID: endpointID,
                localityStatus: locality,
                isAcknowledged: endpoint.externalRouteAcknowledged,
                underlyingBackendReadiness: rawReadiness,
                isFreshLocalityObservation: !usedCachedLocality,
                localityObservationSequence: observationLocalitySeq,
                backendReadinessObservationSequence: initialBackendProbeSeq
            )
            if errorGate.requiresAcknowledgementBeforeTurn {
                return (.requiresExternalRouteAcknowledgement(locality), errorGate)
            }
            return (rawReadiness, errorGate)
        case .requiresExternalRouteAcknowledgement(let reportedLocality):
            if let syncBackend = backend as? any OllamaLocalitySynchronizing {
                if usedCachedLocality && locality.isVerifiedLocal {
                    let reclassified = await classifyOllamaEndpointWithSequence(endpoint)
                    let reRouteMatched = await syncBackend.synchronizeOllamaLocalityStatus(
                        reclassified.status,
                        expectedRoute: OllamaRouteDescriptor(endpoint: endpoint),
                        observationSequence: reclassified.sequence
                    )
                    if !reRouteMatched {
                        let mismatchLocality = OllamaLocalityStatus.externalUnverifiedRoute(
                            reason: "Active backend route does not match configured Ollama endpoint route."
                        )
                        return (
                            .requiresExternalRouteAcknowledgement(mismatchLocality),
                            OllamaRouteGateEvaluation(
                                endpointID: endpointID,
                                localityStatus: mismatchLocality,
                                isAcknowledged: false,
                                underlyingBackendReadiness: nil,
                                isFreshLocalityObservation: false,
                                localityObservationSequence: nil,
                                isRouteMismatch: true
                            )
                        )
                    }
                    let reprobeSeq = allocateBackendReadinessObservationSequence()
                    let reprobedReadiness = await backend.probeReadiness()
                    switch reprobedReadiness {
                    case .unavailable, .networkError, .authRequired, .quotaOrRateLimited:
                        let errorGate = OllamaRouteGateEvaluation(
                            endpointID: endpointID,
                            localityStatus: reclassified.status,
                            isAcknowledged: endpoint.externalRouteAcknowledged,
                            underlyingBackendReadiness: reprobedReadiness,
                            isFreshLocalityObservation: true,
                            localityObservationSequence: reclassified.sequence,
                            backendReadinessObservationSequence: reprobeSeq
                        )
                        if errorGate.requiresAcknowledgementBeforeTurn {
                            return (.requiresExternalRouteAcknowledgement(reclassified.status), errorGate)
                        }
                        return (reprobedReadiness, errorGate)
                    case .requiresExternalRouteAcknowledgement(let reprobedLocality):
                        if !reclassified.status.isVerifiedLocal {
                            let freshGate = OllamaRouteGateEvaluation(
                                endpointID: endpointID,
                                localityStatus: reclassified.status,
                                isAcknowledged: endpoint.externalRouteAcknowledged,
                                underlyingBackendReadiness: nil,
                                isFreshLocalityObservation: true,
                                localityObservationSequence: reclassified.sequence,
                                backendReadinessObservationSequence: reprobeSeq
                            )
                            if endpoint.externalRouteAcknowledged {
                                return (.ready, freshGate)
                            }
                            return (.requiresExternalRouteAcknowledgement(reclassified.status), freshGate)
                        }
                        let backendReportedGate = OllamaRouteGateEvaluation(
                            endpointID: endpointID,
                            localityStatus: reprobedLocality,
                            isAcknowledged: endpoint.externalRouteAcknowledged,
                            underlyingBackendReadiness: nil,
                            isFreshLocalityObservation: false,
                            localityObservationSequence: nil,
                            backendReadinessObservationSequence: reprobeSeq,
                            isBackendIndependentExternalReport: true
                        )
                        if endpoint.externalRouteAcknowledged {
                            return (.ready, backendReportedGate)
                        }
                        return (.requiresExternalRouteAcknowledgement(reprobedLocality), backendReportedGate)
                    case .ready:
                        let freshGate = OllamaRouteGateEvaluation(
                            endpointID: endpointID,
                            localityStatus: reclassified.status,
                            isAcknowledged: endpoint.externalRouteAcknowledged,
                            underlyingBackendReadiness: nil,
                            isFreshLocalityObservation: true,
                            localityObservationSequence: reclassified.sequence,
                            backendReadinessObservationSequence: reprobeSeq
                        )
                        if freshGate.requiresAcknowledgementBeforeTurn {
                            return (.requiresExternalRouteAcknowledgement(reclassified.status), freshGate)
                        }
                        return (.ready, freshGate)
                    }
                }
                if locality.isVerifiedLocal {
                    let backendReportedGate = OllamaRouteGateEvaluation(
                        endpointID: endpointID,
                        localityStatus: reportedLocality,
                        isAcknowledged: endpoint.externalRouteAcknowledged,
                        underlyingBackendReadiness: nil,
                        isFreshLocalityObservation: false,
                        localityObservationSequence: nil,
                        backendReadinessObservationSequence: initialBackendProbeSeq,
                        isBackendIndependentExternalReport: true
                    )
                    if endpoint.externalRouteAcknowledged {
                        return (.ready, backendReportedGate)
                    }
                    return (.requiresExternalRouteAcknowledgement(reportedLocality), backendReportedGate)
                }
                let enforcedGate = OllamaRouteGateEvaluation(
                    endpointID: endpointID,
                    localityStatus: locality,
                    isAcknowledged: endpoint.externalRouteAcknowledged,
                    underlyingBackendReadiness: nil,
                    isFreshLocalityObservation: !usedCachedLocality,
                    localityObservationSequence: observationLocalitySeq,
                    backendReadinessObservationSequence: initialBackendProbeSeq
                )
                if endpoint.externalRouteAcknowledged {
                    return (.ready, enforcedGate)
                }
                return (.requiresExternalRouteAcknowledgement(locality), enforcedGate)
            }
            let enforcedGate = OllamaRouteGateEvaluation(
                endpointID: endpointID,
                localityStatus: reportedLocality,
                isAcknowledged: endpoint.externalRouteAcknowledged,
                underlyingBackendReadiness: nil,
                isFreshLocalityObservation: true,
                localityObservationSequence: probeLocalitySeq ?? allocateLocalityObservationSequence(),
                backendReadinessObservationSequence: initialBackendProbeSeq
            )
            if endpoint.externalRouteAcknowledged {
                return (.ready, enforcedGate)
            }
            return (.requiresExternalRouteAcknowledgement(reportedLocality), enforcedGate)
        case .ready:
            if gate.requiresAcknowledgementBeforeTurn {
                return (.requiresExternalRouteAcknowledgement(locality), gate)
            }
            return (.ready, gate)
        }
    }

    /// Enriches a backend's `ProvenanceBadge` so any unverified or cloud-routed Ollama selection honestly
    /// discloses external transmission and its `External: Ollama Cloud` / `External: Unverified Ollama Route`
    /// hop warning even after the user acknowledges external routing (`DESIGN.md` §3.5.3, §5.5, §7.1 #5).
    public func enrichProvenanceBadge(
        _ badge: ProvenanceBadge,
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration],
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        imageAttached: Bool = false
    ) -> ProvenanceBadge {
        guard case .configuredEndpoint(let endpointID) = selection,
              let endpoint = endpoints.first(where: { $0.id == endpointID }),
              endpoint.preset == .ollama,
              let locality = ollamaLocalityStatuses[endpointID] else {
            return badge
        }

        var enriched = badge
        if locality.isVerifiedLocal {
            enriched.externalHopWarning = nil
            let host = endpoint.canonicalOrigin?.host.lowercased()
            let isLoopbackHost = (host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]")
            if isLoopbackHost {
                enriched.transmitsExternally = false
                enriched.transmittedModalities = []
                if enriched.payerLabel == "User API Key" {
                    enriched.payerLabel = "Local Hardware"
                }
                enriched.formattedSentSummary = ProvenanceBadge.formatSentSummary(
                    transmitsExternally: false,
                    transmittedModalities: [],
                    activeCustomRuleCount: enriched.activeCustomRuleCount
                )
            }
            return enriched
        }

        enriched.transmitsExternally = true
        enriched.externalHopWarning = locality.badgeLabel
        if enriched.transmittedModalities.isEmpty {
            var modalities: Set<TransmittedModality> = [
                .systemPrompt,
                .userTranscript,
                .axOcrCandidates
            ]
            if enriched.activeCustomRuleCount > 0 {
                modalities.insert(.customInstructions)
            }
            if imageAttached && endpoint.effectiveAcceptsStillImages {
                modalities.insert(.stillImageROI)
            }
            enriched.transmittedModalities = modalities
        }
        if enriched.payerLabel == "Local Hardware" {
            enriched.payerLabel = "User API Key"
        }
        enriched.formattedSentSummary = ProvenanceBadge.formatSentSummary(
            transmitsExternally: true,
            transmittedModalities: enriched.transmittedModalities,
            activeCustomRuleCount: enriched.activeCustomRuleCount
        )
        return enriched
    }

    // MARK: - Speech Pack Install (Byte Progress Bridge & Fail-Closed Handling) & Settings Navigation

    public func requestSpeechPackInstall(
        locale: String,
        speechAssetsOverride: (any SpeechAssetManaging)? = nil,
        onProgress: (@Sendable (SpeechLocaleInstallProgress) -> Void)? = nil
    ) async -> SpeechPackInstallOutcome {
        let activeSpeechAssets = speechAssetsOverride ?? speechAssets
        let normalized = Self.normalizedLocaleIdentifier(locale)
        let canonicalLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(normalized)
        let progressLock = OSAllocatedUnfairLock<SpeechLocaleInstallProgress?>(initialState: nil)
        var failureMessage: String?

        do {
            try await activeSpeechAssets.requestInstallWithProgress(locale: normalized) { rawProgress in
                let normalizedProgress: SpeechLocaleInstallProgress = {
                    var progress = rawProgress
                    progress.localeIdentifier = SpeechReadinessProbe.canonicalLocaleIdentifier(
                        rawProgress.localeIdentifier.isEmpty ? canonicalLocale : rawProgress.localeIdentifier
                    )
                    return progress
                }()
                progressLock.withLock { $0 = normalizedProgress }
                onProgress?(normalizedProgress)
            }
        } catch {
            failureMessage = error.localizedDescription
        }

        let supported = await activeSpeechAssets.supportedLocales()
        let installed = await activeSpeechAssets.installedLocales()
        let isNowInstalled = SpeechReadinessProbe.containsLocale(normalized, in: installed)
        let lastObservedProgress = progressLock.withLock { $0 }

        let pauseState: SessionState?
        let finalProgress: SpeechLocaleInstallProgress
        if isNowInstalled {
            pauseState = nil
            let resolvedBytes = lastObservedProgress?.totalBytes ?? lastObservedProgress?.completedBytes
            finalProgress = SpeechLocaleInstallProgress(
                localeIdentifier: canonicalLocale,
                phase: .installed,
                completedBytes: resolvedBytes,
                totalBytes: lastObservedProgress?.totalBytes,
                fractionCompleted: 1.0,
                errorDescription: nil
            )
            if lastObservedProgress?.phase != .installed {
                onProgress?(finalProgress)
            }
        } else {
            pauseState = .paused(.speechAssetMissing(localeIdentifier: normalized))
            if failureMessage == nil {
                failureMessage = lastObservedProgress?.errorDescription
                    ?? "Speech pack '\(normalized)' remains uninstalled."
            }
            finalProgress = SpeechLocaleInstallProgress(
                localeIdentifier: canonicalLocale,
                phase: .failed,
                completedBytes: lastObservedProgress?.completedBytes,
                totalBytes: lastObservedProgress?.totalBytes,
                fractionCompleted: lastObservedProgress?.fractionCompleted ?? 0.0,
                errorDescription: failureMessage
            )
            if lastObservedProgress?.phase != .failed || lastObservedProgress?.errorDescription != failureMessage {
                onProgress?(finalProgress)
            }
        }

        return SpeechPackInstallOutcome(
            localeIdentifier: normalized,
            supportedLocales: supported,
            installedLocales: installed,
            isInstalled: isNowInstalled,
            resultingVoicePauseState: pauseState,
            failureReason: failureMessage,
            latestProgress: finalProgress
        )
    }

    public func openSettings(for target: SettingsNavigationTarget) {
        permissionMonitor.openSettings(for: target)
    }

    // MARK: - Canonical §6.2 Backend Readiness Mapping

    public static func sessionState(for readiness: BackendReadiness) -> SessionState? {
        switch readiness {
        case .ready:
            return nil
        case .unavailable(let reason):
            return .paused(.modelUnavailable(reason))
        case .authRequired:
            return .paused(.authRequired)
        case .quotaOrRateLimited:
            return .paused(.quotaOrRateLimited)
        case .networkError:
            return .paused(.networkError)
        case .requiresExternalRouteAcknowledgement:
            return .paused(.modelChanged)
        }
    }

    public static func presentation(
        for readiness: BackendReadiness,
        modality: InputModality = .text
    ) -> SessionStatePresentation? {
        guard let state = sessionState(for: readiness) else {
            return nil
        }
        return SessionStatePresentation.resolve(for: state, modality: modality)
    }

    public static func normalizedLocaleIdentifier(_ locale: String, fallback: String = "ja_JP") -> String {
        let trimmed = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}
