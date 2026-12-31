import Foundation
import Observation
import SkydiveCore

private struct QueuedCoordinatorCommand {
    let enqueuedStopGeneration: UInt64
    var enqueuedCoordinatorExplicitStopGen: UInt64
    var enqueuedHardStopAbortEpoch: UInt64
    var enqueuedWhileStopTaskActive: Bool
    let uiDesiredSelectionSeq: UInt64?
    let operation: @Sendable (SessionCoordinator, StopBarrierSnapshot) async -> PreparedCoordinatorTurn?
}

@MainActor
@Observable
public final class SessionUIStore: SessionCoordinating {
    public var sessionState: SessionState = .idle
    public var inputModality: InputModality = .text
    public var composerTypingState: ComposerTypingState = .inactive
    public var actionSpeedProfile: ActionSpeedProfile = .balanced
    public var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    public var transcriptEntries: [TranscriptEntry] = []
    public var turnInspectorEntries: [TurnInspectorEntry] = []
    public var isTurnInspectorPresented: Bool = false
    public var hasActiveOverlays: Bool = false
    public var activeAnnotations: [ResolvedAnnotationItem] = []

    public var hasCompletedInitialOnboarding: Bool = false
    public var permissionStatuses: [PermissionKind: Bool] = [:]
    public var supportedSpeechLocales: Set<String> = []
    public var installedSpeechLocales: Set<String> = []
    public var selectedSpeechLocale: String = SessionCoordinator.defaultSpeechLocale
    public var hasAudioInputDevice: Bool = false
    public var savedModelSelection: SavedModelSelection = .appleFoundationModels
    public var endpointConfigurations: [EndpointConfiguration] = []
    public var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]
    public var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    public var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    public var lastQuotaOrLimitNotice: String? = nil
    public var summonShortcut: KeyboardShortcutSpec = .defaultControlSpace
    public var initialInputModalityPreference: InputModality = .text
    public var ttsVoiceIdentifier: String? = nil
    public var ttsRate: Float = SessionCoordinator.defaultTTSRate
    public var isTTSMuted: Bool = false
    public var appearanceMode: AppearanceMode = .dark
    public var hudSnapCorner: HUDSnapCorner = .topCenter
    public var isEvalJSONLLoggingEnabled: Bool = false
    public var onOpenSettingsTab: ((SettingsTabID) -> Void)? = nil
    public var onOpenSignInOrUpdateKey: (() -> Void)? = nil

    public var microphoneAuthorizationState: MicrophoneAuthorizationState = .authorized
    public var isMicMuted: Bool = false
    public var isTTSSpeaking: Bool = false
    public var lastAudioDiagnosticNotice: String? = nil
    public var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    public var activeSpeculativePreviewRing: SpeculativePreviewRing? = nil
    public var customInstructionRules: [CustomInstructionRule] = []
    public var customInstructionBudget: CustomInstructionBudgetSnapshot = .empty
    public var customInstructionValidationMessage: String? = nil
    public var planRevision: UInt64 = 0
    public var stalePostCorrectionActionCount: Int = 0

    @ObservationIgnored
    public let coordinator: SessionCoordinator

    @ObservationIgnored
    private let projectionStreamContinuation: AsyncStream<SessionCoordinatorProjection>.Continuation

    @ObservationIgnored
    private var initialRegistrationTask: Task<Void, Never>?

    @ObservationIgnored
    private var streamListenerTask: Task<Void, Never>?

    @ObservationIgnored
    private var lastAppliedRevision: UInt64?

    @ObservationIgnored
    private var minimumAcceptableStreamRevision: UInt64?

    @ObservationIgnored
    private var isLocalStopLatchActive: Bool = false

    @ObservationIgnored
    private var stopGeneration: UInt64 = 0

    @ObservationIgnored
    private var activeStopTask: Task<[ExplicitStopOutcome], Never>? = nil

    @ObservationIgnored
    private var lastCompletedUIStopBarrier: (uiStopGen: UInt64, outcomes: [ExplicitStopOutcome])? = nil

    @ObservationIgnored
    private var pendingCommandQueue: [QueuedCoordinatorCommand] = []

    @ObservationIgnored
    private var commandDrainTask: Task<Void, Never>?

    @ObservationIgnored
    private var inFlightTurnTasks: [UUID: Task<Void, Never>] = [:]

    @ObservationIgnored
    private var inFlightProbeTasks: [UUID: Task<Void, Never>] = [:]

    @ObservationIgnored
    internal var onBeforeCommandPreExecRecheckForTesting: (@Sendable () async -> Void)?

    @ObservationIgnored
    internal var onAfterCommandPreExecRecheckBeforeCoordinatorCallForTesting: (@Sendable () async -> Void)?

    @ObservationIgnored
    internal var onProjectionFetchedInSyncForTesting: (@Sendable () async -> Void)?

    internal var hasInFlightTurnTasksForTesting: Bool {
        !inFlightTurnTasks.isEmpty
    }

    internal var minimumAcceptableStreamRevisionForTesting: UInt64? {
        minimumAcceptableStreamRevision
    }

    public convenience init() {
        self.init(coordinator: SessionCoordinator())
    }

    public init(coordinator: SessionCoordinator) {
        self.coordinator = coordinator
        let (stream, continuation) = AsyncStream.makeStream(of: SessionCoordinatorProjection.self)
        self.projectionStreamContinuation = continuation
        let registrationID = UUID()

        let registrationTask = Task { @MainActor in
            await coordinator.registerProjectionContinuation(
                id: registrationID,
                continuation: continuation
            )
        }
        self.initialRegistrationTask = registrationTask

        self.streamListenerTask = Task { @MainActor [weak self] in
            await registrationTask.value
            for await projection in stream {
                guard let self else {
                    break
                }
                self.applyProjection(projection)
            }
        }
    }

    deinit {
        projectionStreamContinuation.finish()
        streamListenerTask?.cancel()
        for command in pendingCommandQueue {
            if let seq = command.uiDesiredSelectionSeq {
                coordinator.endUIDesiredSelectionIntentSynchronously(seq: seq)
            }
        }
        for task in inFlightTurnTasks.values {
            task.cancel()
        }
    }

    public var statePresentation: SessionStatePresentation {
        SessionStatePresentation.resolve(
            for: sessionState,
            modality: inputModality,
            composerTyping: composerTypingState
        )
    }

    // MARK: - Deterministic Test & Host Synchronization

    public func syncFromCoordinator() async {
        await initialRegistrationTask?.value
        while !Task.isCancelled {
            while let stopTask = activeStopTask {
                _ = await stopTask.value
            }
            guard !Task.isCancelled else { return }
            let genBefore = stopGeneration
            let coordStopGenBefore = coordinator.currentExplicitStopGenerationNonisolated()
            let hardStopEpochBefore = coordinator.currentHardStopAbortEpochNonisolated()
            let latest = await coordinator.projection()
            if let hook = onProjectionFetchedInSyncForTesting {
                onProjectionFetchedInSyncForTesting = nil
                await hook()
            }
            guard !Task.isCancelled else { return }
            if stopGeneration == genBefore
                && coordinator.currentExplicitStopGenerationNonisolated() == coordStopGenBefore
                && coordinator.currentHardStopAbortEpochNonisolated() == hardStopEpochBefore
                && activeStopTask == nil
                && !(isLocalStopLatchActive && latest.sessionState != .stopped) {
                applyProjection(latest, force: true)
                return
            }
        }
    }

    public func flushCommands(awaitInFlightTurns: Bool = true) async {
        await initialRegistrationTask?.value
        while activeStopTask != nil
            || commandDrainTask != nil
            || !pendingCommandQueue.isEmpty
            || !inFlightProbeTasks.isEmpty
            || (awaitInFlightTurns && !inFlightTurnTasks.isEmpty) {
            if let stopTask = activeStopTask {
                _ = await stopTask.value
                continue
            }
            if commandDrainTask == nil && !pendingCommandQueue.isEmpty {
                startDrainingCommandQueueIfNeeded()
            }
            if let activeDrain = commandDrainTask {
                await activeDrain.value
                continue
            }
            if let probeTask = inFlightProbeTasks.values.first {
                await probeTask.value
                continue
            }
            if awaitInFlightTurns, let turnTask = inFlightTurnTasks.values.first {
                await turnTask.value
            }
        }
        await syncFromCoordinator()
    }

    // MARK: - M1a Commands

    public func submitUserText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        isLocalStopLatchActive = false
        composerTypingState = .inactive
        dispatchCoordinatorTurnCommand { coordinator, barrier in
            await coordinator.prepareUserTextTurn(trimmed, expectedStopBarrier: barrier)
        }
    }

    public func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {
        composerTypingState = ComposerTypingState(
            isFocused: isFocused,
            hasMarkedText: false,
            hasActiveTyping: hasActiveTyping
        )
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setComposerFocusAndTypingHold(
                isFocused: isFocused,
                hasActiveTyping: hasActiveTyping,
                expectedStopBarrier: barrier
            )
        }
    }

    public func toggleInputModality() {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.toggleInputModality(expectedStopBarrier: barrier)
        }
    }

    public func setMicMuted(_ muted: Bool) {
        isMicMuted = muted
        if muted {
            isTTSSpeaking = false
            activeSpeculativePreviewRing = nil
        }
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setMicMuted(muted, expectedStopBarrier: barrier)
        }
    }

    public func setActionSpeedProfile(_ profile: ActionSpeedProfile) {
        actionSpeedProfile = profile
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setActionSpeedProfile(profile, expectedStopBarrier: barrier)
        }
    }

    public func stopSession() {
        stopGeneration &+= 1
        let myStopGen = stopGeneration
        isLocalStopLatchActive = true
        composerTypingState = .inactive
        isTTSSpeaking = false
        activeSpeculativePreviewRing = nil
        sessionState = .stopped
        let discardedCommands = pendingCommandQueue.filter { $0.enqueuedStopGeneration < myStopGen }
        pendingCommandQueue.removeAll { $0.enqueuedStopGeneration < myStopGen }
        for command in discardedCommands {
            releaseDiscardedSelectionIntent(for: command)
        }
        coordinator.discardPendingUIDesiredSelectionsSynchronously(beforeStopGeneration: myStopGen)

        let coord = coordinator
        let registrationTask = initialRegistrationTask
        let priorStopTask = activeStopTask
        let stopTask = Task<[ExplicitStopOutcome], Never> { @MainActor [weak self] in
            await registrationTask?.value
            let priorOutcomes = await priorStopTask?.value ?? []
            let stopOutcome = await coord.stopSessionReturningBarrier()
            let outcomes = priorOutcomes + [stopOutcome]
            let latest = await coord.projection()
            guard let self else {
                return outcomes
            }
            if self.stopGeneration == myStopGen {
                self.lastCompletedUIStopBarrier = (
                    uiStopGen: myStopGen,
                    outcomes: outcomes
                )
                self.isLocalStopLatchActive = false
                self.activeStopTask = nil
                if self.pendingCommandQueue.isEmpty {
                    self.minimumAcceptableStreamRevision = nil
                    self.applyProjection(latest, force: true)
                }
            }
            return outcomes
        }
        activeStopTask = stopTask
    }

    public func resumeSession() {
        isLocalStopLatchActive = false
        dispatchCoordinatorTurnCommand { coordinator, barrier in
            await coordinator.resumeSessionReturningPreparedTurn(expectedStopBarrier: barrier)
        }
    }

    public func resumeTaskOnlyMuted() {
        isLocalStopLatchActive = false
        dispatchCoordinatorTurnCommand { coordinator, barrier in
            await coordinator.resumeTaskOnlyMutedReturningPreparedTurn(expectedStopBarrier: barrier)
        }
    }

    public func clearAnnotations() {
        activeAnnotations.removeAll()
        hasActiveOverlays = false
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.clearAnnotations(expectedStopBarrier: barrier)
        }
    }

    public func dismissAnnotation(id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        activeAnnotations.removeAll { $0.id == trimmed }
        hasActiveOverlays = !activeAnnotations.isEmpty
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.dismissAnnotation(id: trimmed, expectedStopBarrier: barrier)
        }
    }

    public func attachOverlayPresenter(_ presenter: (any OverlayPresenting)?) {
        let bridge = presenter.map { MainActorOverlayBridge(presenter: $0) }
        if let presenter {
            activeAnnotations = presenter.activeAnnotations
            hasActiveOverlays = !activeAnnotations.isEmpty
            activeSpeculativePreviewRing = presenter.speculativePreviewRing
        } else {
            activeAnnotations = []
            hasActiveOverlays = false
            activeSpeculativePreviewRing = nil
        }
        dispatchCoordinatorCommand { coordinator, _ in
            await coordinator.setOverlayBridge(bridge)
        }
    }

    public func handleInlineControl(_ control: InlineControlID) {
        switch control {
        case .modelSelector, .selectModel:
            onOpenSettingsTab?(.modelsAndAccounts)
            dispatchCoordinatorCommand { coordinator, barrier in
                await coordinator.handleInlineControl(control, expectedStopBarrier: barrier)
            }
        case .signInOrUpdateKey:
            onOpenSettingsTab?(.modelsAndAccounts)
            onOpenSignInOrUpdateKey?()
            dispatchCoordinatorCommand { coordinator, barrier in
                await coordinator.handleInlineControl(control, expectedStopBarrier: barrier)
            }
        case .openPrivacySettings:
            let uiRevokedPermission: PermissionKind?
            if case .paused(.permissionRevoked(let perm)) = sessionState {
                uiRevokedPermission = perm
            } else {
                uiRevokedPermission = nil
            }
            dispatchCoordinatorCommand { coordinator, barrier in
                await coordinator.handleOpenPrivacySettingsInlineControl(
                    fallbackPermission: uiRevokedPermission,
                    expectedStopBarrier: barrier
                )
            }
        case .installSpeechPack:
            let uiMissingLocale: String?
            if case .paused(.speechAssetMissing(let locale)) = sessionState {
                uiMissingLocale = locale
            } else {
                uiMissingLocale = nil
            }
            dispatchCoordinatorCommand { coordinator, barrier in
                await coordinator.handleInstallSpeechPackInlineControl(
                    fallbackLocale: uiMissingLocale,
                    expectedStopBarrier: barrier
                )
            }
        case .switchToTextCmdD:
            isLocalStopLatchActive = false
            dispatchCoordinatorCommand { coordinator, barrier in
                await coordinator.handleInlineControl(.switchToTextCmdD, expectedStopBarrier: barrier)
            }
        case .stopPink, .stopInline:
            stopSession()
        case .resume:
            resumeSession()
        case .resumeTaskOnlyMuted:
            resumeTaskOnlyMuted()
        case .composer:
            break
        default:
            dispatchCoordinatorTurnCommand { coordinator, barrier in
                await coordinator.handleInlineControlReturningPreparedTurn(control, expectedStopBarrier: barrier)
            }
        }
    }

    // MARK: - M1b Commands

    public func refreshSystemReadiness() {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.refreshSystemReadinessIfStopBarrierCurrent(barrier)
        }
    }

    public func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.openPrivacyOrSystemSettings(for: target, expectedStopBarrier: barrier)
        }
    }

    public func requestSpeechPackInstall(locale: String) {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.requestSpeechPackInstall(locale: locale, expectedStopBarrier: barrier)
        }
    }

    public func startWithTextOnly() {
        isLocalStopLatchActive = false
        hasCompletedInitialOnboarding = true
        inputModality = .text
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.startWithTextOnly(expectedStopBarrier: barrier)
        }
    }

    public func selectModel(_ selection: SavedModelSelection) {
        isLocalStopLatchActive = false
        savedModelSelection = selection
        let desiredSeq = coordinator.noteUIDesiredSelectionAndCancelVertexProbesSynchronously(
            selection,
            stopGeneration: stopGeneration
        )
        dispatchCoordinatorCommand(uiDesiredSelectionSeq: desiredSeq) { coordinator, barrier in
            await coordinator.selectModel(selection, expectedStopBarrier: barrier, uiDesiredSelectionSeq: desiredSeq)
        }
    }

    public func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {
        var optimisticConfig = config
        let previousEndpoint = endpointConfigurations.first(where: { $0.id == config.id })
        if optimisticConfig.preset == .ollama {
            if let previous = previousEndpoint {
                let routeOrPresetChanged = OllamaRouteDescriptor(endpoint: previous)
                    != OllamaRouteDescriptor(endpoint: optimisticConfig)
                if routeOrPresetChanged || !previous.externalRouteAcknowledged {
                    optimisticConfig.externalRouteAcknowledged = false
                }
            } else {
                optimisticConfig.externalRouteAcknowledged = false
            }
        } else if let previous = previousEndpoint,
                  (previous.modelIdentifier != optimisticConfig.modelIdentifier
                      || previous.canonicalOrigin != optimisticConfig.canonicalOrigin
                      || previous.baseURLString != optimisticConfig.baseURLString
                      || previous.apiStyle != optimisticConfig.apiStyle
                      || previous.modelSpeedTier != optimisticConfig.modelSpeedTier
                      || previous.vertexProjectID != optimisticConfig.vertexProjectID
                      || previous.vertexLocation != optimisticConfig.vertexLocation
                      || previous.openCodeProviderID != optimisticConfig.openCodeProviderID),
                  previous.externalRouteAcknowledged && optimisticConfig.externalRouteAcknowledged {
            optimisticConfig.externalRouteAcknowledged = false
        }
        let routeChanged = previousEndpoint.map { previous in
            previous.preset != optimisticConfig.preset
                || previous.modelIdentifier != optimisticConfig.modelIdentifier
                || previous.canonicalOrigin != optimisticConfig.canonicalOrigin
                || previous.baseURLString != optimisticConfig.baseURLString
                || previous.apiStyle != optimisticConfig.apiStyle
                || previous.modelSpeedTier != optimisticConfig.modelSpeedTier
                || previous.vertexProjectID != optimisticConfig.vertexProjectID
                || previous.vertexLocation != optimisticConfig.vertexLocation
                || previous.openCodeProviderID != optimisticConfig.openCodeProviderID
        } ?? false
        if routeChanged {
            if previousEndpoint?.preset == .geminiVertexADC || optimisticConfig.preset == .geminiVertexADC {
                coordinator.cancelInFlightVertexProbesSynchronously(for: config.id)
            }
            latestConnectionProbeResults.removeValue(forKey: config.id)
            if provenanceBadge.sourceEndpointID == config.id {
                provenanceBadge.sourceEndpointID = nil
                provenanceBadge.vertexADCDisclosure = nil
            }
        }
        if let existingIndex = endpointConfigurations.firstIndex(where: { $0.id == config.id }) {
            endpointConfigurations[existingIndex] = optimisticConfig
        } else {
            endpointConfigurations.append(optimisticConfig)
        }
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.upsertEndpointConfiguration(config, apiKey: apiKey, expectedStopBarrier: barrier)
        }
    }

    public func ensurePresetEndpointConfiguredIfAbsent(_ config: EndpointConfiguration) {
        var sanitized = config
        if sanitized.preset == .ollama {
            sanitized.externalRouteAcknowledged = false
        }
        let sanitizedCopy = sanitized
        if !endpointConfigurations.contains(where: { $0.id == sanitizedCopy.id }) {
            endpointConfigurations.append(sanitizedCopy)
        }
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.upsertEndpointConfiguration(
                sanitizedCopy,
                apiKey: nil,
                insertOnlyIfAbsent: true,
                expectedStopBarrier: barrier
            )
        }
    }

    public func updateEndpointCapabilityOverrides(
        for endpointID: UUID,
        fallbackConfiguration: EndpointConfiguration,
        visionOverride: Bool?,
        structuredJSONOverride: Bool?
    ) {
        if let existingIndex = endpointConfigurations.firstIndex(where: { $0.id == endpointID }) {
            if let visionOverride {
                endpointConfigurations[existingIndex].visionOverride = visionOverride
            }
            if let structuredJSONOverride {
                endpointConfigurations[existingIndex].structuredJSONOverride = structuredJSONOverride
            }
        } else {
            var sanitized = fallbackConfiguration
            sanitized.id = endpointID
            if sanitized.preset == .ollama {
                sanitized.externalRouteAcknowledged = false
            }
            if let visionOverride {
                sanitized.visionOverride = visionOverride
            }
            if let structuredJSONOverride {
                sanitized.structuredJSONOverride = structuredJSONOverride
            }
            endpointConfigurations.append(sanitized)
        }
        let fallbackCopy = fallbackConfiguration
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.updateEndpointCapabilityOverrides(
                for: endpointID,
                fallbackConfiguration: fallbackCopy,
                visionOverride: visionOverride,
                structuredJSONOverride: structuredJSONOverride,
                expectedStopBarrier: barrier
            )
        }
    }

    public func acknowledgeExternalRoute(for endpointID: UUID) {
        guard let current = endpointConfigurations.first(where: { $0.id == endpointID }),
              current.canonicalOrigin != nil else {
            return
        }
        acknowledgeExternalRoute(
            for: endpointID,
            expectedRoute: OllamaRouteDescriptor(endpoint: current)
        )
    }

    public func acknowledgeExternalRoute(
        for endpointID: UUID,
        expectedRoute: OllamaRouteDescriptor?
    ) {
        guard let expectedRoute,
              expectedRoute.canonicalOrigin != nil,
              let existingIndex = endpointConfigurations.firstIndex(where: { $0.id == endpointID }),
              OllamaRouteDescriptor(endpoint: endpointConfigurations[existingIndex]) == expectedRoute else {
            return
        }
        endpointConfigurations[existingIndex].externalRouteAcknowledged = true
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.acknowledgeExternalRoute(
                for: endpointID,
                expectedRoute: expectedRoute,
                expectedStopBarrier: barrier
            )
        }
    }

    public func testConnectionAndCapabilities(for endpointID: UUID) {
        let probeTaskID = UUID()
        dispatchCoordinatorCommand { [weak self] coordinator, barrier in
            await MainActor.run { [weak self] in
                guard let self else { return }
                let probeTask = Task { @MainActor [weak self] in
                    await coordinator.testConnectionAndCapabilities(for: endpointID, expectedStopBarrier: barrier)
                    guard let self else { return }
                    self.inFlightProbeTasks.removeValue(forKey: probeTaskID)
                    if !Task.isCancelled
                        && self.commandDrainTask == nil
                        && self.pendingCommandQueue.isEmpty
                        && self.activeStopTask == nil
                        && !self.isLocalStopLatchActive {
                        let latest = await coordinator.projection()
                        if !Task.isCancelled
                            && self.commandDrainTask == nil
                            && self.pendingCommandQueue.isEmpty
                            && self.activeStopTask == nil
                            && !self.isLocalStopLatchActive {
                            self.applyProjection(latest, force: false)
                        }
                    }
                }
                self.inFlightProbeTasks[probeTaskID] = probeTask
            }
        }
    }

    public func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) {
        summonShortcut = shortcut
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setSummonShortcut(shortcut, expectedStopBarrier: barrier)
        }
    }

    public func setInitialInputModalityPreference(_ modality: InputModality) {
        initialInputModalityPreference = modality
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setInitialInputModalityPreference(modality, expectedStopBarrier: barrier)
        }
    }

    public func setSelectedSpeechLocale(_ locale: String) {
        let trimmed = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        selectedSpeechLocale = trimmed
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setSelectedSpeechLocale(trimmed, expectedStopBarrier: barrier)
        }
    }

    public func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {
        let trimmedVoice = voiceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedVoice = (trimmedVoice?.isEmpty == false) ? trimmedVoice : nil
        let normalizedRate = SessionCoordinator.normalizedTTSRate(rate)
        ttsVoiceIdentifier = normalizedVoice
        ttsRate = normalizedRate
        isTTSMuted = muted
        if muted {
            isTTSSpeaking = false
        }
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setTTSPreferences(
                voiceID: normalizedVoice,
                rate: normalizedRate,
                muted: muted,
                expectedStopBarrier: barrier
            )
        }
    }

    public func setAppearanceMode(_ mode: AppearanceMode) {
        appearanceMode = mode
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setAppearanceMode(mode, expectedStopBarrier: barrier)
        }
    }

    public func setHUDSnapCorner(_ corner: HUDSnapCorner) {
        hudSnapCorner = corner
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setHUDSnapCorner(corner, expectedStopBarrier: barrier)
        }
    }

    public func clearTurnInspector() {
        turnInspectorEntries.removeAll()
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.clearTurnInspector(expectedStopBarrier: barrier)
        }
    }

    public func setEvalJSONLLoggingEnabled(_ enabled: Bool) {
        isEvalJSONLLoggingEnabled = enabled
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setEvalJSONLLoggingEnabled(enabled, expectedStopBarrier: barrier)
        }
    }

    // MARK: - M3 Commands & Evaluation Seams

    @discardableResult
    public func requestMicrophonePermissionIfNotDetermined() async -> Bool {
        await flushCommands()
        let granted = await coordinator.requestMicrophonePermissionIfNotDetermined()
        await syncFromCoordinator()
        return granted
    }

    public func createCustomInstruction(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String,
        isEnabled: Bool
    ) {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.createCustomInstruction(
                scope: scope,
                appDisplayName: appDisplayName,
                instructionText: instructionText,
                isEnabled: isEnabled,
                expectedStopBarrier: barrier
            )
        }
    }

    public func updateCustomInstruction(_ rule: CustomInstructionRule) {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.updateCustomInstruction(rule, expectedStopBarrier: barrier)
        }
    }

    public func deleteCustomInstruction(id: UUID) {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.deleteCustomInstruction(id: id, expectedStopBarrier: barrier)
        }
    }

    public func reorderCustomInstructions(orderedIDs: [UUID]) {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.reorderCustomInstructions(orderedIDs: orderedIDs, expectedStopBarrier: barrier)
        }
    }

    public func setCustomInstructionEnabled(id: UUID, isEnabled: Bool) {
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.setCustomInstructionEnabled(id: id, isEnabled: isEnabled, expectedStopBarrier: barrier)
        }
    }

    public func dismissCustomInstructionValidationMessage() {
        customInstructionValidationMessage = nil
        dispatchCoordinatorCommand { coordinator, barrier in
            await coordinator.dismissCustomInstructionValidationMessage(expectedStopBarrier: barrier)
        }
    }

    public func activateVoiceListeningForEvaluation() async {
        isLocalStopLatchActive = false
        await flushCommands()
        await coordinator.activateVoiceListeningForEvaluation()
        await syncFromCoordinator()
    }

    public func activateTextModeForEvaluation() async {
        isLocalStopLatchActive = false
        await flushCommands()
        await coordinator.activateTextModeForEvaluation()
        await syncFromCoordinator()
    }

    public func setSpeechAssetManagerOverrideForTesting(_ override: (any SpeechAssetManaging)?) async {
        await flushCommands()
        await coordinator.setSpeechAssetManagerOverrideForTesting(override)
        await syncFromCoordinator()
    }

    public func flushPendingCoordinatorCommands() async {
        await flushCommands(awaitInFlightTurns: true)
    }

    public func flushPendingCoordinatorCommands(awaitInFlightTurns: Bool) async {
        await flushCommands(awaitInFlightTurns: awaitInFlightTurns)
    }

    // MARK: - Internal FIFO Command Queue & Projection Bridge

    private func isCommandStopGenerationCurrent(_ command: QueuedCoordinatorCommand) -> Bool {
        command.enqueuedStopGeneration == stopGeneration
            && command.enqueuedCoordinatorExplicitStopGen == coordinator.currentExplicitStopGenerationNonisolated()
            && command.enqueuedHardStopAbortEpoch == coordinator.currentHardStopAbortEpochNonisolated()
    }

    private func releaseDiscardedSelectionIntent(for command: QueuedCoordinatorCommand) {
        if let seq = command.uiDesiredSelectionSeq {
            coordinator.endUIDesiredSelectionIntentSynchronously(seq: seq)
        }
    }

    private func dispatchCoordinatorCommand(
        uiDesiredSelectionSeq: UInt64? = nil,
        _ operation: @escaping @Sendable (SessionCoordinator, StopBarrierSnapshot) async -> Void
    ) {
        dispatchCoordinatorTurnCommand(uiDesiredSelectionSeq: uiDesiredSelectionSeq) { coordinator, barrier in
            await operation(coordinator, barrier)
            return nil
        }
    }

    private func dispatchCoordinatorTurnCommand(
        uiDesiredSelectionSeq: UInt64? = nil,
        _ operation: @escaping @Sendable (SessionCoordinator, StopBarrierSnapshot) async -> PreparedCoordinatorTurn?
    ) {
        pendingCommandQueue.append(
            QueuedCoordinatorCommand(
                enqueuedStopGeneration: stopGeneration,
                enqueuedCoordinatorExplicitStopGen: coordinator.currentExplicitStopGenerationNonisolated(),
                enqueuedHardStopAbortEpoch: coordinator.currentHardStopAbortEpochNonisolated(),
                enqueuedWhileStopTaskActive: activeStopTask != nil,
                uiDesiredSelectionSeq: uiDesiredSelectionSeq,
                operation: operation
            )
        )
        startDrainingCommandQueueIfNeeded()
    }

    private func startDrainingCommandQueueIfNeeded() {
        guard commandDrainTask == nil, !pendingCommandQueue.isEmpty else {
            return
        }

        let coord = coordinator
        let registrationTask = initialRegistrationTask

        commandDrainTask = Task { @MainActor [weak self] in
            await registrationTask?.value
            var skippedStaleCommand = false

            while let self, !self.pendingCommandQueue.isEmpty {
                var command = self.pendingCommandQueue.removeFirst()
                if command.enqueuedWhileStopTaskActive {
                    if command.enqueuedStopGeneration != self.stopGeneration {
                        self.releaseDiscardedSelectionIntent(for: command)
                        skippedStaleCommand = true
                        continue
                    }
                } else if !self.isCommandStopGenerationCurrent(command) {
                    self.releaseDiscardedSelectionIntent(for: command)
                    skippedStaleCommand = true
                    continue
                }
                while let stopTask = self.activeStopTask {
                    _ = await stopTask.value
                }
                guard !Task.isCancelled else {
                    self.releaseDiscardedSelectionIntent(for: command)
                    for remaining in self.pendingCommandQueue {
                        self.releaseDiscardedSelectionIntent(for: remaining)
                    }
                    self.pendingCommandQueue.removeAll()
                    break
                }
                if command.enqueuedWhileStopTaskActive {
                    if command.enqueuedStopGeneration != self.stopGeneration {
                        self.releaseDiscardedSelectionIntent(for: command)
                        skippedStaleCommand = true
                        continue
                    }
                    if let completed = self.lastCompletedUIStopBarrier,
                       completed.uiStopGen == command.enqueuedStopGeneration {
                        for outcome in completed.outcomes {
                            if outcome.preStopExplicitStopGen == command.enqueuedCoordinatorExplicitStopGen {
                                command.enqueuedCoordinatorExplicitStopGen = outcome.ownExplicitStopGen
                            }
                            if let ownHardStopEpoch = outcome.ownCreatedHardStopEpoch,
                               outcome.preStopHardStopEpoch == command.enqueuedHardStopAbortEpoch {
                                command.enqueuedHardStopAbortEpoch = ownHardStopEpoch
                            }
                        }
                    }
                    command.enqueuedWhileStopTaskActive = false
                }
                if !self.isCommandStopGenerationCurrent(command) {
                    self.releaseDiscardedSelectionIntent(for: command)
                    skippedStaleCommand = true
                    continue
                }
                self.minimumAcceptableStreamRevision = await coord.currentProjectionRevision()
                if let hook = self.onBeforeCommandPreExecRecheckForTesting {
                    self.onBeforeCommandPreExecRecheckForTesting = nil
                    await hook()
                }
                while let stopTask = self.activeStopTask {
                    _ = await stopTask.value
                }
                guard !Task.isCancelled else {
                    self.releaseDiscardedSelectionIntent(for: command)
                    for remaining in self.pendingCommandQueue {
                        self.releaseDiscardedSelectionIntent(for: remaining)
                    }
                    self.pendingCommandQueue.removeAll()
                    break
                }
                if !self.isCommandStopGenerationCurrent(command) {
                    self.releaseDiscardedSelectionIntent(for: command)
                    self.minimumAcceptableStreamRevision = nil
                    skippedStaleCommand = true
                    continue
                }

                if let hook = self.onAfterCommandPreExecRecheckBeforeCoordinatorCallForTesting {
                    self.onAfterCommandPreExecRecheckBeforeCoordinatorCallForTesting = nil
                    await hook()
                }
                let expectedBarrier = StopBarrierSnapshot(
                    explicitStopGen: command.enqueuedCoordinatorExplicitStopGen,
                    hardStopAbortEpoch: command.enqueuedHardStopAbortEpoch
                )
                let preparedTurn = await command.operation(coord, expectedBarrier)
                let latest = await coord.projection()

                guard !Task.isCancelled else {
                    break
                }

                if !self.isCommandStopGenerationCurrent(command) {
                    skippedStaleCommand = true
                    if self.pendingCommandQueue.isEmpty && !self.isLocalStopLatchActive && self.activeStopTask == nil {
                        self.minimumAcceptableStreamRevision = nil
                        self.applyProjection(latest, force: false)
                    }
                } else {
                    if let preparedTurn {
                        let taskID = UUID()
                        let launchCommand = command
                        let turnTask = Task { @MainActor [weak self] in
                            await coord.runPreparedTurn(preparedTurn)
                            guard let self else { return }
                            self.inFlightTurnTasks.removeValue(forKey: taskID)
                            if !Task.isCancelled
                                && self.commandDrainTask == nil
                                && self.pendingCommandQueue.isEmpty
                                && self.inFlightTurnTasks.isEmpty
                                && !self.isLocalStopLatchActive
                                && self.activeStopTask == nil
                                && self.isCommandStopGenerationCurrent(launchCommand) {
                                let finalProjection = await coord.projection()
                                if !Task.isCancelled
                                    && self.commandDrainTask == nil
                                    && self.pendingCommandQueue.isEmpty
                                    && self.inFlightTurnTasks.isEmpty
                                    && !self.isLocalStopLatchActive
                                    && self.activeStopTask == nil
                                    && self.isCommandStopGenerationCurrent(launchCommand) {
                                    self.minimumAcceptableStreamRevision = nil
                                    self.applyProjection(finalProjection, force: true)
                                }
                            }
                        }
                        self.inFlightTurnTasks[taskID] = turnTask
                    }
                    if self.pendingCommandQueue.isEmpty {
                        skippedStaleCommand = false
                        self.minimumAcceptableStreamRevision = nil
                        let allowForce = !(self.isLocalStopLatchActive && latest.sessionState != .stopped) && self.activeStopTask == nil
                        self.applyProjection(latest, force: allowForce)
                    }
                }
            }

            if let self,
               skippedStaleCommand,
               self.pendingCommandQueue.isEmpty,
               !self.isLocalStopLatchActive,
               self.activeStopTask == nil,
               !Task.isCancelled {
                let latest = await coord.projection()
                if self.pendingCommandQueue.isEmpty
                    && !self.isLocalStopLatchActive
                    && self.activeStopTask == nil
                    && !Task.isCancelled {
                    self.minimumAcceptableStreamRevision = nil
                    self.applyProjection(latest, force: true)
                }
            }

            guard let self else {
                return
            }
            self.minimumAcceptableStreamRevision = nil
            self.commandDrainTask = nil
            if !self.pendingCommandQueue.isEmpty {
                self.startDrainingCommandQueueIfNeeded()
            }
        }
    }

    internal func applyProjection(_ projection: SessionCoordinatorProjection, force: Bool = false) {
        if (isLocalStopLatchActive || activeStopTask != nil) && projection.sessionState != .stopped {
            return
        }
        if let lastApplied = lastAppliedRevision, projection.revision < lastApplied {
            return
        }
        if !force {
            guard pendingCommandQueue.isEmpty, activeStopTask == nil else {
                return
            }
            if let floorRevision = minimumAcceptableStreamRevision, projection.revision <= floorRevision {
                return
            }
            if let lastApplied = lastAppliedRevision, projection.revision <= lastApplied {
                return
            }
        }
        if let lastApplied = lastAppliedRevision {
            lastAppliedRevision = max(lastApplied, projection.revision)
        } else {
            lastAppliedRevision = projection.revision
        }
        sessionState = projection.sessionState
        inputModality = projection.inputModality
        composerTypingState = projection.composerTypingState
        actionSpeedProfile = projection.actionSpeedProfile
        provenanceBadge = projection.provenanceBadge
        transcriptEntries = projection.transcriptEntries
        turnInspectorEntries = projection.turnInspectorEntries
        activeAnnotations = projection.activeAnnotations
        hasActiveOverlays = projection.hasActiveOverlays
        hasCompletedInitialOnboarding = projection.hasCompletedInitialOnboarding
        permissionStatuses = projection.permissionStatuses
        supportedSpeechLocales = projection.supportedSpeechLocales
        installedSpeechLocales = projection.installedSpeechLocales
        selectedSpeechLocale = projection.selectedSpeechLocale
        hasAudioInputDevice = projection.hasAudioInputDevice
        savedModelSelection = projection.savedModelSelection
        endpointConfigurations = projection.endpointConfigurations
        ollamaLocalityStatuses = projection.ollamaLocalityStatuses
        latestConnectionProbeResults = projection.latestConnectionProbeResults
        keychainPersistenceMode = projection.keychainPersistenceMode
        lastQuotaOrLimitNotice = projection.lastQuotaOrLimitNotice
        summonShortcut = projection.summonShortcut
        initialInputModalityPreference = projection.initialInputModalityPreference
        ttsVoiceIdentifier = projection.ttsVoiceIdentifier
        ttsRate = projection.ttsRate
        isTTSMuted = projection.isTTSMuted
        appearanceMode = projection.appearanceMode
        hudSnapCorner = projection.hudSnapCorner
        isEvalJSONLLoggingEnabled = projection.isEvalJSONLLoggingEnabled
        microphoneAuthorizationState = projection.microphoneAuthorizationState
        isMicMuted = projection.isMicMuted
        isTTSSpeaking = projection.isTTSSpeaking
        lastAudioDiagnosticNotice = projection.lastAudioDiagnosticNotice
        speechPackInstallProgressByLocale = projection.speechPackInstallProgressByLocale
        activeSpeculativePreviewRing = projection.activeSpeculativePreviewRing
        customInstructionRules = projection.customInstructionRules
        customInstructionBudget = projection.customInstructionBudget
        customInstructionValidationMessage = projection.customInstructionValidationMessage
        planRevision = projection.planRevision
        stalePostCorrectionActionCount = projection.stalePostCorrectionActionCount
    }
}
