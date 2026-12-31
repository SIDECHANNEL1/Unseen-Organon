import AppKit
import CoreGraphics
import Foundation
import SkydiveAudio
import SkydiveCore
import SkydiveProviders
import Synchronization
import os

// MARK: - Live Running-Application Inventory Resolver (`activateApp` Display-Name -> BundleID Seam)

public protocol FrontmostApplicationPIDResolving: RunningApplicationResolving {
    func frontmostApplicationPID() -> pid_t?
}

public struct WorkspaceRunningApplicationResolver: FrontmostApplicationPIDResolving, Sendable {
    public init() {}

    public func frontmostApplicationPID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    public func runningRegularApplications() -> [RunningApplicationDescriptor] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app in
                guard let rawBundleID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawBundleID.isEmpty else {
                    return nil
                }
                let bundleDisplayName = app.bundleURL?.deletingPathExtension().lastPathComponent
                return RunningApplicationDescriptor(
                    pid: app.processIdentifier,
                    bundleIdentifier: rawBundleID,
                    localizedName: app.localizedName,
                    bundleDisplayName: bundleDisplayName
                )
            }
    }
}

// MARK: - MainActor Overlay Presenter Bridge (Swift 6 Strict Concurrency Safe)

@MainActor
public final class MainActorOverlayBridge: Sendable {
    public struct OverlayBridgeStateSnapshot: Sendable {
        public let activeAnnotations: [ResolvedAnnotationItem]
        public let speculativePreviewRing: SpeculativePreviewRing?

        public init(
            activeAnnotations: [ResolvedAnnotationItem],
            speculativePreviewRing: SpeculativePreviewRing?
        ) {
            self.activeAnnotations = activeAnnotations
            self.speculativePreviewRing = speculativePreviewRing
        }
    }

    public private(set) var presenter: (any OverlayPresenting)?
    private var externalDismissHandler: (@Sendable (String, [ResolvedAnnotationItem]) -> Void)?
    private var beforeReturningHasPresenterForTesting: (@Sendable () async -> Void)?
    private var beforeReturningPresentForTesting: (@Sendable () async -> Void)?
    private var beforeReturningClearAllForTesting: (@Sendable () async -> Void)?
    private var isProgrammaticMutation: Bool = false

    public init(presenter: (any OverlayPresenting)? = nil) {
        self.presenter = presenter
        bindPresenterCallbacks()
    }

    public var hasPresenter: Bool {
        presenter != nil
    }

    public func setBeforeReturningHasPresenterForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeReturningHasPresenterForTesting = hook
    }

    public func setBeforeReturningPresentForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeReturningPresentForTesting = hook
    }

    public func setBeforeReturningClearAllForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeReturningClearAllForTesting = hook
    }

    public func checkHasPresenter() async -> Bool {
        let available = hasPresenter
        if let hook = beforeReturningHasPresenterForTesting {
            beforeReturningHasPresenterForTesting = nil
            await hook()
        }
        return available
    }

    public func setPresenter(_ newPresenter: (any OverlayPresenting)?) {
        self.presenter = newPresenter
        bindPresenterCallbacks()
    }

    public func setExternalDismissHandler(
        _ handler: (@Sendable (String, [ResolvedAnnotationItem]) -> Void)?
    ) {
        self.externalDismissHandler = handler
    }

    public func attachAndReadStateSnapshot(
        externalDismissHandler: (@Sendable (String, [ResolvedAnnotationItem]) -> Void)?
    ) -> OverlayBridgeStateSnapshot {
        self.externalDismissHandler = externalDismissHandler
        return OverlayBridgeStateSnapshot(
            activeAnnotations: presenter?.activeAnnotations ?? [],
            speculativePreviewRing: presenter?.speculativePreviewRing
        )
    }

    public func currentActiveAnnotations() -> [ResolvedAnnotationItem] {
        presenter?.activeAnnotations ?? []
    }

    public func currentOverlayWindowIDs() -> Set<UInt32> {
        presenter?.overlayWindowIDs ?? []
    }

    public func present(
        annotations: [AnnotationSpec],
        against snapshot: ObservationSnapshot,
        appearanceMode: AppearanceMode
    ) async -> [ResolvedAnnotationItem]? {
        guard let presenter else {
            return nil
        }
        let presented: [ResolvedAnnotationItem]
        do {
            isProgrammaticMutation = true
            defer { isProgrammaticMutation = false }
            presented = presenter.present(
                annotations: annotations,
                against: snapshot,
                appearanceMode: appearanceMode
            )
        }
        if let hook = beforeReturningPresentForTesting {
            beforeReturningPresentForTesting = nil
            await hook()
        }
        return presented
    }

    public func dismissAnnotation(id: String) -> [ResolvedAnnotationItem]? {
        guard let presenter else {
            return nil
        }
        isProgrammaticMutation = true
        defer { isProgrammaticMutation = false }
        presenter.dismissAnnotation(id: id)
        return presenter.activeAnnotations
    }

    @MainActor
    public func dismissAnnotations(ids: [String]) {
        guard let presenter else {
            return
        }
        var seen: Set<String> = []
        var uniqueIDs: [String] = []
        uniqueIDs.reserveCapacity(ids.count)
        for rawID in ids {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else {
                continue
            }
            uniqueIDs.append(trimmed)
        }
        guard !uniqueIDs.isEmpty else {
            return
        }
        isProgrammaticMutation = true
        defer { isProgrammaticMutation = false }
        for id in uniqueIDs {
            presenter.dismissAnnotation(id: id)
        }
    }

    public func clearAll() async {
        guard let presenter else {
            return
        }
        do {
            isProgrammaticMutation = true
            defer { isProgrammaticMutation = false }
            presenter.clearAll()
        }
        if let hook = beforeReturningClearAllForTesting {
            beforeReturningClearAllForTesting = nil
            await hook()
        }
    }

    public func currentSpeculativePreviewRing() -> SpeculativePreviewRing? {
        presenter?.speculativePreviewRing
    }

    @discardableResult
    public func setSpeculativePreview(
        _ target: SpeculativePreviewTarget?,
        appearanceMode: AppearanceMode
    ) -> SpeculativePreviewRing? {
        presenter?.setSpeculativePreview(target, appearanceMode: appearanceMode)
    }

    private func bindPresenterCallbacks() {
        presenter?.onUserDismissedAnnotation = { [weak self] dismissedID, remaining in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !self.isProgrammaticMutation else {
                        return
                    }
                    self.externalDismissHandler?(dismissedID, remaining)
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, !self.isProgrammaticMutation else {
                        return
                    }
                    self.externalDismissHandler?(dismissedID, remaining)
                }
            }
        }
    }
}

private final class CoordinatorTaskCompletionLatch: Sendable {
    private struct State: Sendable {
        var isCompleted: Bool = false
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func markCompleted() {
        let (waiters, timeoutTasks) = lock.withLock { state -> ([CheckedContinuation<Bool, Never>], [Task<Void, Never>]) in
            guard !state.isCompleted else { return ([], []) }
            state.isCompleted = true
            let w = Array(state.waiters.values)
            let t = Array(state.timeoutTasks.values)
            state.waiters.removeAll()
            state.timeoutTasks.removeAll()
            return (w, t)
        }
        for timer in timeoutTasks {
            timer.cancel()
        }
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }

    func wait(timeout: Duration, onTimeout: @escaping @Sendable () -> Void) async -> Bool {
        if lock.withLock({ $0.isCompleted }) {
            return true
        }
        let waiterID = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let alreadyCompleted = lock.withLock { state -> Bool in
                if state.isCompleted {
                    return true
                }
                state.waiters[waiterID] = continuation
                let timerTask = Task.detached { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, let self else { return }
                    let timedOut = self.lock.withLock { state -> CheckedContinuation<Bool, Never>? in
                        guard !state.isCompleted else { return nil }
                        state.timeoutTasks.removeValue(forKey: waiterID)
                        return state.waiters.removeValue(forKey: waiterID)
                    }
                    guard let timedOut else { return }
                    onTimeout()
                    timedOut.resume(returning: false)
                }
                state.timeoutTasks[waiterID] = timerTask
                return false
            }
            if alreadyCompleted {
                continuation.resume(returning: true)
            }
        }
    }
}

private struct TrackedTTSTask {
    let task: Task<Void, Never>
    let completionLatch: CoordinatorTaskCompletionLatch
}

// MARK: - Lock-Free Local Abort Epoch Controller (Default & Unit-Test Seam)

public final class LocalAbortEpochController: AbortControlling, Sendable {
    public let syntheticEventNonce: UInt64
    public let events: AsyncStream<AbortEvent>

    private let continuation: AsyncStream<AbortEvent>.Continuation
    private let epochSource: AbortEpochSource
    private let actingFlag: Atomic<Bool>
    private let ownSurfaceBox: OwnSurfaceBox
    private struct BroadcastEpochState: Sendable {
        var latestBroadcastAbortEpoch: UInt64 = 0
        var latestHardStopBroadcastEpoch: UInt64 = 0
    }

    private let broadcastEpochLock = OSAllocatedUnfairLock<BroadcastEpochState>(initialState: BroadcastEpochState())

    public init(
        initialEpoch: UInt64 = 1,
        syntheticEventNonce: UInt64 = UInt64.random(in: 1...UInt64.max)
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: AbortEvent.self)
        self.syntheticEventNonce = syntheticEventNonce == 0 ? 1 : syntheticEventNonce
        self.events = stream
        self.continuation = continuation
        self.epochSource = AbortEpochSource(initialEpoch: initialEpoch)
        self.actingFlag = Atomic<Bool>(false)
        self.ownSurfaceBox = OwnSurfaceBox()
    }

    public func start() throws {}

    public func stop() {}

    public func currentEpoch() -> UInt64 {
        epochSource.currentEpoch
    }

    public func issueToken(isSessionActing: Bool) -> AbortToken {
        epochSource.issueToken(isSessionActing: isSessionActing)
    }

    public func setActingState(_ isActing: Bool) {
        actingFlag.store(isActing, ordering: .releasing)
    }

    public var isActing: Bool {
        actingFlag.load(ordering: .acquiring)
    }

    public func ownSurfaceSnapshot() -> OwnSurfaceSnapshot {
        ownSurfaceBox.read()
    }

    @discardableResult
    public func triggerExplicitStop(branch: AbortTriggerBranch) -> AbortEvent {
        emitAbort(branch: branch, triggerAtContinuousTicks: MonotonicTime.nowTicks())
    }

    @discardableResult
    public func triggerExplicitStopWithPreEpoch(branch: AbortTriggerBranch) -> ExplicitStopCutoffResult {
        emitAbortWithPreEpoch(branch: branch, triggerAtContinuousTicks: MonotonicTime.nowTicks())
    }

    @discardableResult
    public func emitAbort(
        branch: AbortTriggerBranch,
        triggerAtContinuousTicks: UInt64 = MonotonicTime.nowTicks()
    ) -> AbortEvent {
        emitAbortWithPreEpoch(branch: branch, triggerAtContinuousTicks: triggerAtContinuousTicks).event
    }

    @discardableResult
    public func emitAbortWithPreEpoch(
        branch: AbortTriggerBranch,
        triggerAtContinuousTicks: UInt64 = MonotonicTime.nowTicks()
    ) -> ExplicitStopCutoffResult {
        actingFlag.store(false, ordering: .releasing)
        let (newEpoch, previousHardStopEpoch, invokeCallbacks) = broadcastEpochLock.withLock { state -> (UInt64, UInt64, @Sendable () -> Void) in
            let deferred = epochSource.bumpEpochDeferringCallbacks()
            let previousHardStop = state.latestHardStopBroadcastEpoch
            state.latestBroadcastAbortEpoch = max(state.latestBroadcastAbortEpoch, deferred.newEpoch)
            if branch.resultingSessionState == .stopped {
                state.latestHardStopBroadcastEpoch = max(state.latestHardStopBroadcastEpoch, deferred.newEpoch)
            }
            return (deferred.newEpoch, previousHardStop, deferred.invokeCallbacks)
        }
        invokeCallbacks()
        let cutoffTicks = max(triggerAtContinuousTicks, MonotonicTime.nowTicks())
        let event = AbortEvent(
            newEpoch: newEpoch,
            branch: branch,
            triggerAtContinuousTicks: triggerAtContinuousTicks,
            cutoffCompletedAtContinuousTicks: cutoffTicks
        )
        continuation.yield(event)
        return ExplicitStopCutoffResult(
            event: event,
            previousHardStopAbortEpoch: previousHardStopEpoch
        )
    }

    public var broadcastsOnSilentEpochBump: Bool { false }

    @discardableResult
    public func bumpEpochSilently() -> UInt64 {
        actingFlag.store(false, ordering: .releasing)
        return epochSource.bumpEpoch()
    }

    public func latestExternalAbortEpoch() -> UInt64 {
        broadcastEpochLock.withLock { $0.latestBroadcastAbortEpoch }
    }

    public func latestHardStopAbortEpoch() -> UInt64 {
        broadcastEpochLock.withLock { $0.latestHardStopBroadcastEpoch }
    }

    public func updateOwnSurfaces(_ snapshot: OwnSurfaceSnapshot) {
        ownSurfaceBox.write(snapshot)
    }
}

// MARK: - Stop Barrier Snapshot & Explicit Stop Outcome

public struct StopBarrierSnapshot: Sendable, Equatable {
    public let explicitStopGen: UInt64
    public let hardStopAbortEpoch: UInt64

    public init(explicitStopGen: UInt64, hardStopAbortEpoch: UInt64) {
        self.explicitStopGen = explicitStopGen
        self.hardStopAbortEpoch = hardStopAbortEpoch
    }
}

internal struct ExplicitStopOutcome: Sendable, Equatable {
    let preStopExplicitStopGen: UInt64
    let ownExplicitStopGen: UInt64
    let preStopHardStopEpoch: UInt64
    let ownCreatedHardStopEpoch: UInt64?
}

internal struct PreparedCoordinatorTurn: Sendable {
    let userUtterance: String
    let turnID: UUID
    let generation: UInt64
    let expectedStopBarrier: StopBarrierSnapshot
}

// MARK: - Coordinator Projection & Scripted Open-Loop T4 Result

public struct SessionCoordinatorProjection: Sendable, Equatable {
    public var revision: UInt64
    public var sessionState: SessionState
    public var inputModality: InputModality
    public var isMicMuted: Bool
    public var composerTypingState: ComposerTypingState
    public var actionSpeedProfile: ActionSpeedProfile
    public var provenanceBadge: ProvenanceBadge
    public var transcriptEntries: [TranscriptEntry]
    public var turnInspectorEntries: [TurnInspectorEntry]
    public var hasActiveOverlays: Bool
    public var activeAnnotations: [ResolvedAnnotationItem]
    public var hasCompletedInitialOnboarding: Bool
    public var permissionStatuses: [PermissionKind: Bool]
    public var supportedSpeechLocales: Set<String>
    public var installedSpeechLocales: Set<String>
    public var selectedSpeechLocale: String
    public var hasAudioInputDevice: Bool
    public var savedModelSelection: SavedModelSelection
    public var endpointConfigurations: [EndpointConfiguration]
    public var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]
    public var latestConnectionProbeResults: [UUID: ConnectionProbeResult]
    public var keychainPersistenceMode: KeychainPersistenceMode
    public var lastQuotaOrLimitNotice: String?
    public var summonShortcut: KeyboardShortcutSpec
    public var initialInputModalityPreference: InputModality
    public var ttsVoiceIdentifier: String?
    public var ttsRate: Float
    public var isTTSMuted: Bool
    public var appearanceMode: AppearanceMode
    public var hudSnapCorner: HUDSnapCorner
    public var isEvalJSONLLoggingEnabled: Bool
    public var microphoneAuthorizationState: MicrophoneAuthorizationState
    public var isTTSSpeaking: Bool
    public var lastAudioDiagnosticNotice: String?
    public var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress]
    public var activeSpeculativePreviewRing: SpeculativePreviewRing?
    public var customInstructionRules: [CustomInstructionRule]
    public var customInstructionBudget: CustomInstructionBudgetSnapshot
    public var customInstructionValidationMessage: String?
    public var planRevision: UInt64
    public var stalePostCorrectionActionCount: Int

    public init(
        revision: UInt64,
        sessionState: SessionState,
        inputModality: InputModality,
        isMicMuted: Bool,
        composerTypingState: ComposerTypingState,
        actionSpeedProfile: ActionSpeedProfile,
        provenanceBadge: ProvenanceBadge,
        transcriptEntries: [TranscriptEntry],
        turnInspectorEntries: [TurnInspectorEntry],
        hasActiveOverlays: Bool,
        activeAnnotations: [ResolvedAnnotationItem] = [],
        hasCompletedInitialOnboarding: Bool,
        permissionStatuses: [PermissionKind: Bool],
        supportedSpeechLocales: Set<String>,
        installedSpeechLocales: Set<String>,
        selectedSpeechLocale: String,
        hasAudioInputDevice: Bool,
        lastQuotaOrLimitNotice: String?,
        savedModelSelection: SavedModelSelection = .appleFoundationModels,
        endpointConfigurations: [EndpointConfiguration] = [],
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:],
        latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:],
        keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain,
        summonShortcut: KeyboardShortcutSpec = .defaultControlSpace,
        initialInputModalityPreference: InputModality = .text,
        ttsVoiceIdentifier: String? = nil,
        ttsRate: Float = 0.5,
        isTTSMuted: Bool = false,
        appearanceMode: AppearanceMode = .dark,
        hudSnapCorner: HUDSnapCorner = .topCenter,
        isEvalJSONLLoggingEnabled: Bool = false,
        microphoneAuthorizationState: MicrophoneAuthorizationState = .authorized,
        isTTSSpeaking: Bool = false,
        lastAudioDiagnosticNotice: String? = nil,
        speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:],
        activeSpeculativePreviewRing: SpeculativePreviewRing? = nil,
        customInstructionRules: [CustomInstructionRule] = [],
        customInstructionBudget: CustomInstructionBudgetSnapshot = .empty,
        customInstructionValidationMessage: String? = nil,
        planRevision: UInt64 = 0,
        stalePostCorrectionActionCount: Int = 0
    ) {
        self.revision = revision
        self.sessionState = sessionState
        self.inputModality = inputModality
        self.isMicMuted = isMicMuted
        self.composerTypingState = composerTypingState
        self.actionSpeedProfile = actionSpeedProfile
        self.provenanceBadge = provenanceBadge
        self.transcriptEntries = transcriptEntries
        self.turnInspectorEntries = turnInspectorEntries
        self.hasActiveOverlays = hasActiveOverlays
        self.activeAnnotations = activeAnnotations
        self.hasCompletedInitialOnboarding = hasCompletedInitialOnboarding
        self.permissionStatuses = permissionStatuses
        self.supportedSpeechLocales = supportedSpeechLocales
        self.installedSpeechLocales = installedSpeechLocales
        self.selectedSpeechLocale = selectedSpeechLocale
        self.hasAudioInputDevice = hasAudioInputDevice
        self.lastQuotaOrLimitNotice = lastQuotaOrLimitNotice
        self.savedModelSelection = savedModelSelection
        self.endpointConfigurations = endpointConfigurations
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.latestConnectionProbeResults = latestConnectionProbeResults
        self.keychainPersistenceMode = keychainPersistenceMode
        self.summonShortcut = summonShortcut
        self.initialInputModalityPreference = initialInputModalityPreference
        self.ttsVoiceIdentifier = ttsVoiceIdentifier
        self.ttsRate = ttsRate
        self.isTTSMuted = isTTSMuted
        self.appearanceMode = appearanceMode
        self.hudSnapCorner = hudSnapCorner
        self.isEvalJSONLLoggingEnabled = isEvalJSONLLoggingEnabled
        self.microphoneAuthorizationState = microphoneAuthorizationState
        self.isTTSSpeaking = isTTSSpeaking
        self.lastAudioDiagnosticNotice = lastAudioDiagnosticNotice
        self.speechPackInstallProgressByLocale = speechPackInstallProgressByLocale
        self.activeSpeculativePreviewRing = activeSpeculativePreviewRing
        self.customInstructionRules = customInstructionRules
        self.customInstructionBudget = customInstructionBudget
        self.customInstructionValidationMessage = customInstructionValidationMessage
        self.planRevision = planRevision
        self.stalePostCorrectionActionCount = stalePostCorrectionActionCount
    }
}

public struct ScriptedOpenLoopPlanResult: Sendable, Equatable {
    public static let t4StepCount = 6
    public static let defaultT4TargetsQuartzPt: [CGPoint] = [
        CGPoint(x: 160, y: 220),
        CGPoint(x: 280, y: 220),
        CGPoint(x: 400, y: 220),
        CGPoint(x: 160, y: 300),
        CGPoint(x: 280, y: 300),
        CGPoint(x: 400, y: 300)
    ]

    public var speedProfile: ActionSpeedProfile
    public var stepPeriodMs: Int
    public var emittedRecords: [MotorDispatchRecord]
    public var finalSessionState: SessionState
    public var abortEvent: AbortEvent?
    public var triggerStepIndex: Int
    public var postTriggerMotorEvents: Int

    public init(
        speedProfile: ActionSpeedProfile,
        emittedRecords: [MotorDispatchRecord],
        finalSessionState: SessionState,
        abortEvent: AbortEvent?
    ) {
        self.speedProfile = speedProfile
        self.stepPeriodMs = speedProfile.totalStepDurationMs
        self.emittedRecords = emittedRecords
        self.finalSessionState = finalSessionState
        self.abortEvent = abortEvent

        let commitRecords = emittedRecords.filter { $0.kind != .cgCursorEaseMove }
        if let triggerTicks = abortEvent?.triggerAtContinuousTicks {
            self.triggerStepIndex = commitRecords
                .filter { $0.emittedAtContinuousTicks <= triggerTicks }
                .map(\.stepIndex)
                .max() ?? 0
            self.postTriggerMotorEvents = emittedRecords
                .filter { $0.emittedAtContinuousTicks > triggerTicks }
                .count
        } else {
            self.triggerStepIndex = commitRecords.map(\.stepIndex).max() ?? 0
            self.postTriggerMotorEvents = 0
        }
    }
}

// MARK: - Internal Zero-Coupling Protocol Fallbacks

private struct WeakRef<Object: AnyObject & Sendable>: Sendable {
    weak var value: Object?
}

private final class WeakSendableBox<Object: AnyObject & Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<WeakRef<Object>>

    init(_ object: Object) {
        self.lock = OSAllocatedUnfairLock(initialState: WeakRef(value: object))
    }

    var value: Object? {
        lock.withLock { $0.value }
    }
}

private struct DefaultEmptyPerceptionCapturer: PerceptionCapturing, Sendable {
    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: MonotonicTime.nowTicks()
        )
    }
}

private struct DefaultUnavailableAppleFMBackend: ModelBackend, Sendable {
    let id: BackendID = .appleFoundationModels
    let latencyClass: BackendLatencyClass = .classBLocalOrFM

    func probeReadiness() async -> BackendReadiness {
        .unavailable(.modelNotReady)
    }

    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            acceptsLiveAudio: false,
            acceptsLiveVideo: false,
            structuredOutput: .generable,
            supportsStreaming: true,
            contextWindowTokens: nil,
            tokenCounter: .exactRuntime,
            allowsConcurrentTurns: false
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        ProvenanceBadge(
            brainLabel: "Apple FM -> This Mac",
            payerLabel: "Local Hardware",
            transmittedModalities: [],
            transmitsExternally: false,
            activeCustomRuleCount: activeCustomRuleCount
        )
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        0
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: ProviderError.modelUnavailable(.modelNotReady))
        }
    }

    func cancelActiveTurn() async {}
}

private actor DefaultNoOpMotorExecutor: MotorExecuting {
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
        return .failed("Motor executor not configured.")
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

/// Zero-disk toggleable `EvalRecording` fallback used when no external `EvalJSONLRecorder` is injected.
/// Off by default (`DESIGN.md` §6.5).
private actor DefaultInMemoryToggleEvalRecorder: EvalRecording {
    private var enabled: Bool = false

    func setEnabled(_ enabled: Bool) async {
        self.enabled = enabled
    }

    func isEnabled() async -> Bool {
        enabled
    }

    func record(_ entry: EvalRunRecord) async throws {}
}

// MARK: - SessionCoordinator Actor

public actor SessionCoordinator {
    public static let defaultSpeechLocale = "ja_JP"
    public static let defaultTTSRate: Float = 0.5
    public static let maxStepsPerUtterance = 12
    public static let maxConsecutivePreFireDriftDrops = 3

    private let perception: any PerceptionCapturing
    private let screenCapturer: (any ScreenCapturing)?
    private let postActionVerifier: (any PostActionVerifying)?
    private var overlayBridge: MainActorOverlayBridge?
    private let contextBudgeter: any ContextBudgeting
    private var backendInstanceGeneration: UInt64 = 0
    private var backend: any ModelBackend {
        didSet {
            if Self.backendsDiffer(oldValue, backend) {
                backendInstanceGeneration &+= 1
            }
        }
    }
    private let motorExecutor: any MotorExecuting
    private let abortController: any AbortControlling
    private let permissionMonitor: PermissionMonitor
    private let speechAssets: any SpeechAssetManaging
    private var speechAssetsOverride: (any SpeechAssetManaging)? = nil
    private let audioController: any AudioSessionControlling
    private let speechInput: (any SpeechInputControlling)?
    private let speechOutput: (any SpeechOutputControlling)?
    private let customInstructionStore: any CustomInstructionStoring
    private let hasExplicitCustomInstructionStore: Bool
    private let runningAppResolver: any RunningApplicationResolving
    private let readinessController: SystemReadinessController
    private let modelSwitchController: ModelSwitchController
    private let capabilityProber: any ConnectionCapabilityProbing
    private let evalRecorder: any EvalRecording
    private let hasExplicitProviderWiring: Bool
    private let hasExplicitEvalRecorder: Bool

    private var effectiveSpeechAssets: any SpeechAssetManaging {
        speechAssetsOverride ?? speechAssets
    }

    private var stateTransitionGeneration: UInt64 = 0
    private var state: SessionState = .idle {
        didSet {
            if state != oldValue || state.isPaused {
                stateTransitionGeneration &+= 1
            }
            if state.isPaused || state == .stopped {
                invalidatePendingVoiceActivationIfDisallowedByCurrentState()
            }
        }
    }
    private var lastAppliedSamplingMode: CaptureStreamSamplingMode = .inactiveZeroFPS
    private var captureSamplingSyncGeneration: UInt64 = 0
    private var inFlightCaptureSamplingSyncCount: Int = 0
    private var inputModality: InputModality = .text
    private var isMicMuted: Bool = false
    private var desiredModalityAfterPermissionGrant: InputModality? = nil
    private var composerTypingState: ComposerTypingState = .inactive
    private var actionSpeedProfile: ActionSpeedProfile = .balanced
    private var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    private var rawProvenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    private var activeTurnDisclosedImageAttached: (turnGeneration: UInt64, imageAttached: Bool)? = nil
    private var transcriptStore: TranscriptStore = TranscriptStore()
    private var turnInspectorBuffer: TurnInspectorBuffer = TurnInspectorBuffer()
    private var hasActiveOverlays: Bool = false
    private var activeAnnotations: [ResolvedAnnotationItem] = []
    private var overlayPresentationGeneration: UInt64 = 0
    private var previewPresentationGeneration: UInt64 = 0
    private var overlayBridgeSequence: UInt64 = 0
    private var lastCommittedAnnotationPayload: (specs: [AnnotationSpec], snapshot: ObservationSnapshot)? = nil
    private var onAfterOverlayBridgeSnapshotReadForTesting: (@Sendable () async -> Void)?
    private var onAfterSpeculativePreviewSetForTesting: (@Sendable (SpeculativePreviewTarget?) async -> Void)?

    private var hasCompletedInitialOnboarding: Bool = false
    private var permissionStatuses: [PermissionKind: Bool] = [:]
    private var microphoneAuthorizationState: MicrophoneAuthorizationState = .authorized
    private var supportedSpeechLocales: Set<String> = []
    private var installedSpeechLocales: Set<String> = []
    private var selectedSpeechLocale: String = SessionCoordinator.defaultSpeechLocale
    private var hasAudioInputDevice: Bool = false
    private var savedModelSelection: SavedModelSelection = .appleFoundationModels
    private var isFirstLaunchModelDefault: Bool = true
    private var adoptedDirectInjectedBackendToken: UUID? = nil
    private var activeAdoptedEndpointConfig: EndpointConfiguration? = nil
    private var adoptedEndpointKeyRevisions: [UUID: UInt64] = [:]
    private var adoptedEndpointActiveOriginKeyRevisions: [UUID: UInt64] = [:]
    private var endpointConfigurations: [EndpointConfiguration] = []
    private var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]
    private var latestAdoptedOllamaLocalitySequenceByEndpointID: [UUID: UInt64] = [:]
    private var activeOllamaLocalityRevision: UInt64 = 0
    private struct BackendIndependentExternalOllamaReport: Equatable {
        let endpointID: UUID
        let route: OllamaRouteDescriptor
        let locality: OllamaLocalityStatus
    }

    private var activeBackendOllamaRoute: OllamaRouteDescriptor?? = nil
    private var activeBackendIndependentExternalOllamaReport: BackendIndependentExternalOllamaReport? = nil
    private var latestAdoptedBackendReadinessSequence: UInt64 = 0
    private var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    private var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    private var latestAdoptedKeychainModeSequence: UInt64 = 0
    private var latestUnacknowledgedRouteUnderlyingReadiness: BackendReadiness? = nil
    private var lastQuotaOrLimitNotice: String? = nil
    private var summonShortcut: KeyboardShortcutSpec = .defaultControlSpace
    private var initialInputModalityPreference: InputModality = .text
    private var ttsVoiceIdentifier: String? = nil
    private var ttsRate: Float = SessionCoordinator.defaultTTSRate
    private var isTTSMuted: Bool = false
    private var appearanceMode: AppearanceMode = .dark
    private var hudSnapCorner: HUDSnapCorner = .topCenter
    private var isEvalJSONLLoggingEnabled: Bool = false

    private var isTTSSpeaking: Bool = false
    private var lastAudioDiagnosticNotice: String? = nil
    private var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    private var activeSpeechInstallTokensByLocale: [String: UUID] = [:]
    private var activeSpeculativePreviewRing: SpeculativePreviewRing? = nil
    private var customInstructionRules: [CustomInstructionRule] = []
    private var customInstructionBudget: CustomInstructionBudgetSnapshot = .empty
    private var customInstructionValidationMessage: String? = nil
    private var isCustomInstructionValidationMessageFromLoadError: Bool = false
    private var customInstructionRevision: UInt64 = 0
    private var customInstructionSnapshotGeneration: UInt64 = 0
    private var hasLoadedInitialCustomInstructions: Bool = true

    private var speculativeEngine: SpeculativeSpeechEngine = SpeculativeSpeechEngine()
    private var speculativeOnsetSnapshot: ObservationSnapshot? = nil
    private var speculativeOnsetSnapshotFrontmostPID: pid_t? = nil
    private var speculativeOnsetCaptureTask: Task<ObservationSnapshot?, Never>? = nil
    private var speculativeOnsetUtteranceID: UUID? = nil
    private var speculativeOnsetRefreshAttemptedForUtteranceID: UUID? = nil
    private var speculativeOnsetRefreshAttemptedPID: pid_t? = nil
    private var activeSpeechUtteranceID: UUID? = nil
    private var activeVoiceTurnTask: Task<Void, Never>? = nil
    private var handledSpeechEventCount: UInt64 = 0
    private var speechListeningSessionEpoch: UInt64 = 1
    private var voiceActivationGeneration: UInt64 = 0
    private var voiceListeningIntentActive: Bool = false
    private var activeSpeechInputSessionID: UInt64? = nil
    private var activeSpeechInputSessionReady: Bool = false
    private var activeSpeechInputSessionLocale: String? = nil
    private var activeAudioControllerLocale: String? = nil
    private var activeSpeechInputSessionRequiresLocaleReconcile: Bool = false
    private var lastUnstoppedSpeechInputSessionID: UInt64? = nil
    private var pendingVoiceActivationContext: (
        generation: UInt64,
        stopBarrier: StopBarrierSnapshot,
        stateGuard: VoiceActivationStateGuard?,
        targetLocale: String
    )? = nil
    private var pendingInvalidatedVoiceCancellationWatermark: UInt64 = 0
    private var lastFlushedInvalidatedVoiceCancellationWatermark: UInt64 = 0
    private var activeVoiceSessionStopBarrier: StopBarrierSnapshot? = nil
    private var speechLocaleSelectionGeneration: UInt64 = 0
    private var pendingVoiceLocaleSwitchOnListening: String? = nil
    private var speechUtteranceGeneration: UInt64 = 0
    private var utteranceGenerationByID: [UUID: UInt64] = [:]
    private var utteranceGenerationOrder: [UUID] = []
    private var seenSpeechUtteranceEpochByID: [UUID: UInt64] = [:]
    private var seenSpeechUtteranceOrder: [UUID] = []
    private var retiredSpeechUtteranceSet: Set<UUID> = []
    private var retiredSpeechUtteranceOrder: [UUID] = []

    private var activeTaskGoalSummary: String? = nil
    private var isExecutingMidTaskCorrection: Bool = false
    private var activeCorrectionUtteranceID: UUID? = nil
    private var activeCorrectionPreEpoch: UInt64? = nil
    private var activeCorrectionTriggerTicks: UInt64? = nil
    private var interruptedTurnMinStepIndex: Int = 1
    private var countedStaleMotorStepIndices: Set<Int> = []
    private var stalePostCorrectionActionCount: Int = 0

    private var activeTTSTask: Task<Void, Never>? = nil
    private var activeTTSCompletionLatch: CoordinatorTaskCompletionLatch? = nil
    private var inFlightTTSTasks: [UUID: TrackedTTSTask] = [:]
    private var activeTTSPlaybackID: UUID? = nil
    private var ttsPlaybackGeneration: UInt64 = 0
    private var currentlySpokenReplyText: String? = nil
    private var lastSpokenReplyTextInTurn: String? = nil

    private struct EnabledCustomRuleDisclosureSignature: Equatable {
        let id: UUID
        let scope: CustomInstructionScope
        let formattedPromptRuleLine: String

        init(_ rule: CustomInstructionRule) {
            self.id = rule.id
            self.scope = rule.scope
            self.formattedPromptRuleLine = rule.formattedPromptRuleLine
        }
    }

    private static func enabledCustomRuleDisclosureSignature(
        from rules: [CustomInstructionRule]
    ) -> [EnabledCustomRuleDisclosureSignature] {
        CustomInstructionRuleValidator.sortCanonically(rules)
            .filter(\.isEnabled)
            .map(EnabledCustomRuleDisclosureSignature.init)
    }

    private var activeCustomRules: [String] = []
    private var activeCustomRuleDisclosedGeneration: UInt64 = 0
    private var turnDisclosedEnabledRulesSignature: [EnabledCustomRuleDisclosureSignature]? = nil
    private var stepHistorySummary: [String] = []
    private var lastStepHistoryFrontmostPID: pid_t? = nil
    private var pendingResumeUtterance: String? = nil
    private var requiresFreshObservationOnResume: Bool = false
    private var latestObservationSnapshot: ObservationSnapshot? = nil
    private var latestReadinessSnapshot: SystemReadinessSnapshot? = nil

    private var hasRestoredInitialConfiguration: Bool = true
    private var hasLoadedPersistedEndpoints: Bool = true
    private var hasPendingEndpointsConvergence: Bool = false
    private var adoptedEndpointsConvergenceSequence: UInt64 = 0
    private var hasExplicitModelSelectionOrInjection: Bool = false
    private var hasAdoptedExplicitModelSelectionOrInjection: Bool = false
    private var persistedEndpointsLoadTask: Task<Void, Never>? = nil
    private var initialRestorationTask: Task<Void, Never>? = nil
    private var onWaitingForPersistedEndpointsLoadForTesting: (@Sendable () -> Void)? = nil
    private var onAfterReconcileBarrierVersionCheckForTesting: (@Sendable () async -> Void)? = nil
    private var onAfterReconcileEntryVersionCheckForTesting: (@Sendable () async -> Void)? = nil
    private var modelSwitchSequence: UInt64 = 0
    private var endpointMutationSequence: UInt64 = 0
    private var adoptedControllerStateVersion: UInt64 = 0
    private var adoptedSelectionStateVersion: UInt64 = 0
    private var readinessRefreshGeneration: UInt64 = 0
    private var modelConfigRevision: UInt64 = 0
    private var connectionProbeSequenceByEndpointID: [UUID: UInt64] = [:]
    private let vertexSelectionRegistry: VertexSelectionAbortRegistry

    @discardableResult
    public nonisolated func noteUIDesiredSelectionAndCancelVertexProbesSynchronously(
        _ selection: SavedModelSelection,
        stopGeneration: UInt64 = 0
    ) -> UInt64 {
        vertexSelectionRegistry.noteUIDesiredSelection(selection, stopGeneration: stopGeneration)
    }

    public nonisolated func discardPendingUIDesiredSelectionsSynchronously(
        beforeStopGeneration minStopGeneration: UInt64
    ) {
        vertexSelectionRegistry.discardPendingUIDesiredSelections(beforeStopGeneration: minStopGeneration)
    }

    public nonisolated func endUIDesiredSelectionIntentSynchronously(seq: UInt64) {
        vertexSelectionRegistry.endSelectionIntent(seq: seq)
    }

    public nonisolated func cancelInFlightVertexProbesSynchronously(notMatching selection: SavedModelSelection) {
        _ = vertexSelectionRegistry.cancelNonMatching(selection)
    }

    public nonisolated func cancelInFlightVertexProbesSynchronously(for endpointID: UUID) {
        vertexSelectionRegistry.cancelEndpoint(endpointID)
    }

    private func cancelInFlightVertexProbes(notMatching selection: SavedModelSelection) {
        for endpointID in vertexSelectionRegistry.cancelNonMatching(selection) {
            connectionProbeSequenceByEndpointID[endpointID, default: 0] &+= 1
        }
    }

    private func cancelInFlightVertexProbes(for endpointID: UUID) {
        vertexSelectionRegistry.cancelEndpoint(endpointID)
    }

    private func registerVertexProbeAbortToken(
        for endpointID: UUID,
        parentToken: AbortToken? = nil,
        isSessionActing: Bool = false
    ) -> (runID: UUID, token: AbortToken) {
        vertexSelectionRegistry.acquireToken(
            for: endpointID,
            parentToken: parentToken,
            isSessionActing: isSessionActing
        )
    }

    private func unregisterVertexProbeAbortToken(for endpointID: UUID, runID: UUID) {
        vertexSelectionRegistry.releaseToken(for: endpointID, runID: runID)
    }

    private func vertexEndpointIDIfVertex(selection: SavedModelSelection, in endpoints: [EndpointConfiguration]) -> UUID? {
        guard case .configuredEndpoint(let endpointID) = selection,
              endpoints.first(where: { $0.id == endpointID })?.preset == .geminiVertexADC else {
            return nil
        }
        return endpointID
    }

    private struct EvaluatedReadinessApplyResult: Sendable {
        let applied: Bool
        let activeLocalityAccepted: Bool
    }

    private struct EvaluatedSystemReadiness: Sendable {
        let snapshot: SystemReadinessSnapshot
        let microphoneAuthorizationState: MicrophoneAuthorizationState
        let keychainMode: KeychainPersistenceMode
        let evalLoggingEnabled: Bool?
        let rawBadge: ProvenanceBadge
        let evaluatedModelSwitchSequence: UInt64
        let evaluatedModelConfigRevision: UInt64
        let evaluatedBackendInstanceGeneration: UInt64
        let evaluatedCustomInstructionRevision: UInt64
        let evaluatedCustomRuleDisclosedGeneration: UInt64
        let evaluatedActiveCustomRuleCount: Int
        let refreshGeneration: UInt64
        let keychainModeObservationSequence: UInt64
        let evaluatedOllamaRoutesByID: [UUID: OllamaRouteDescriptor]
        let backendOllamaRoute: OllamaRouteDescriptor?
    }

    private var snapshotEpochCounter: UInt64 = 0
    private var turnGeneration: UInt64 = 0
    private var planRevision: UInt64 = 0
    private var stepCounter: Int = 0
    private var projectionRevision: UInt64 = 0

    private var lastHandledAbortEpoch: UInt64 = 0
    private var lastHandledHardStopAbortEpoch: UInt64 = 0
    private var lastCompletedHardStopAbortEpoch: UInt64 = 0
    private var inFlightHardStopAbortEpochs: [UUID: UInt64] = [:]
    private var inFlightExplicitStopGenerations: Set<UInt64> = []
    private var explicitStopGeneration: UInt64 = 0
    private let explicitStopGenerationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var ignoredInternalAbortEpochs: Set<UInt64> = []
    private var receivedIgnoredLegacyInternalEpochs: Set<UInt64> = []
    private var hasActiveLiveVoiceUtterance: Bool {
        activeSpeechUtteranceID != nil || activeCorrectionUtteranceID != nil
    }
    internal struct ExplicitStopPostDrainObservation: Sendable, Equatable {
        let drainCompleted: Bool
        let didDrainNewExternalAbort: Bool
        let deduplicatedAtCheck2: Bool
    }
    private var abortDrainTimeoutDuration: Duration = .milliseconds(250)
    private var lastExplicitStopPostDrainObservation: ExplicitStopPostDrainObservation? = nil

    private var lastObservedAbortEvent: AbortEvent? = nil
    private var nowTicksProvider: @Sendable () -> UInt64 = { MonotonicTime.nowTicks() }
    private var lateStreamDeltasRejectedCount: Int = 0
    private var lateStreamDeltasExecutedCount: Int = 0

    private struct PendingBackendCancellation {
        let id: UUID
        let targetBackendID: BackendID
        let targetObjectIdentifier: ObjectIdentifier?
        let task: Task<Void, Never>
    }

    private struct ActiveExecutionConfigChangeSummary {
        let didChangeSelectionOrBackendID: Bool
        let didChangeSelectionOrBackend: Bool
        let didChangeModelOrOrigin: Bool
        let didChangeExecutionConfig: Bool
        let didRevokeOrRequireExternalAck: Bool
    }

    private var composerHoldWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pendingBackendCancellations: [UUID: PendingBackendCancellation] = [:]
    private var projectionContinuations: [UUID: AsyncStream<SessionCoordinatorProjection>.Continuation] = [:]

    public init() {
        let localAbort = LocalAbortEpochController()
        let defaultFM = DefaultUnavailableAppleFMBackend()
        let permMonitor = PermissionMonitor()
        let speechProbe = SpeechReadinessProbe()
        let classifier = FailClosedOllamaTagClassifier()
        let vertexRegistry = VertexSelectionAbortRegistry(initialCommittedSelection: .appleFoundationModels)
        let readinessCtrl = SystemReadinessController(
            permissionMonitor: permMonitor,
            speechAssets: speechProbe,
            availabilityProvider: nil,
            ollamaClassifier: classifier,
            vertexSelectionRegistry: vertexRegistry
        )
        let switchCtrl = ModelSwitchController(
            configurationStore: InMemoryProviderConfigurationStore(),
            backendBuilder: DefaultOrchestratorBackendBuilder.makeSessionIsolated(
                appleFMFactory: { defaultFM }
            )
        )

        self.perception = DefaultEmptyPerceptionCapturer()
        self.screenCapturer = nil
        self.postActionVerifier = nil
        self.overlayBridge = nil
        self.contextBudgeter = ContextBudgeter()
        self.backend = defaultFM
        self.motorExecutor = DefaultNoOpMotorExecutor()
        self.abortController = localAbort
        self.permissionMonitor = permMonitor
        self.speechAssets = speechProbe
        self.audioController = NoOpAudioSessionController()
        self.speechInput = nil
        self.speechOutput = nil
        self.customInstructionStore = InMemoryCustomInstructionStore()
        self.hasExplicitCustomInstructionStore = false
        self.hasLoadedInitialCustomInstructions = true
        self.runningAppResolver = WorkspaceRunningApplicationResolver()
        self.vertexSelectionRegistry = vertexRegistry
        self.readinessController = readinessCtrl
        self.modelSwitchController = switchCtrl
        self.capabilityProber = FailClosedConnectionCapabilityProber(ollamaClassifier: classifier)
        self.evalRecorder = DefaultInMemoryToggleEvalRecorder()
        self.hasExplicitProviderWiring = false
        self.hasExplicitEvalRecorder = false
        self.hasRestoredInitialConfiguration = true
        self.hasLoadedPersistedEndpoints = true
        self.hasPendingEndpointsConvergence = false
        self.hasExplicitModelSelectionOrInjection = false
        self.hasAdoptedExplicitModelSelectionOrInjection = false
        self.lastHandledAbortEpoch = localAbort.currentEpoch()
        self.lastHandledHardStopAbortEpoch = localAbort.latestHardStopAbortEpoch()
        self.lastCompletedHardStopAbortEpoch = localAbort.latestHardStopAbortEpoch()
        self.permissionStatuses = permMonitor.statuses()
        self.microphoneAuthorizationState = permMonitor.microphoneAuthorizationState()
        self.hasAudioInputDevice = permMonitor.hasAudioInputDevice()

        let eventsStream = localAbort.events
        let weakSelf = WeakSendableBox(self)
        Task {
            for await event in eventsStream {
                guard let coordinator = weakSelf.value else {
                    break
                }
                await coordinator.handleAbortEvent(event)
            }
        }
    }

    public init(
        perception: any PerceptionCapturing,
        contextBudgeter: (any ContextBudgeting)? = nil,
        backend: any ModelBackend,
        motorExecutor: any MotorExecuting,
        abortController: (any AbortControlling)? = nil,
        permissionMonitor: PermissionMonitor? = nil,
        permissionChecker: (any PermissionChecking)? = nil,
        speechAssets: (any SpeechAssetManaging)? = nil,
        audioController: (any AudioSessionControlling)? = nil,
        selectedSpeechLocale: String = SessionCoordinator.defaultSpeechLocale,
        configurationStore: (any ProviderConfigurationStoring)? = nil,
        backendBuilder: (any ModelBackendBuilding)? = nil,
        ollamaClassifier: (any OllamaLocalityClassifying)? = nil,
        capabilityProber: (any ConnectionCapabilityProbing)? = nil,
        evalRecorder: (any EvalRecording)? = nil,
        availabilityProvider: (any AvailabilityProviding)? = nil,
        screenCapturer: (any ScreenCapturing)? = nil,
        postActionVerifier: (any PostActionVerifying)? = nil,
        overlayBridge: MainActorOverlayBridge? = nil,
        speechInput: (any SpeechInputControlling)? = nil,
        speechOutput: (any SpeechOutputControlling)? = nil,
        customInstructionStore: (any CustomInstructionStoring)? = nil,
        runningAppResolver: (any RunningApplicationResolving)? = nil
    ) {
        let resolvedAbort = abortController ?? LocalAbortEpochController()
        let resolvedPermissionMonitor: PermissionMonitor
        if let permissionMonitor {
            resolvedPermissionMonitor = permissionMonitor
        } else if let permissionChecker {
            resolvedPermissionMonitor = PermissionMonitor(checker: permissionChecker)
        } else {
            resolvedPermissionMonitor = PermissionMonitor()
        }

        let resolvedSpeechAssets = speechAssets ?? SpeechReadinessProbe()
        let resolvedClassifier: any OllamaLocalityClassifying = ollamaClassifier ?? FailClosedOllamaTagClassifier()
        let explicitWiring = (configurationStore != nil) || (backendBuilder != nil)
        let initialCommittedSelection: SavedModelSelection? = explicitWiring
            ? nil
            : ModelSwitchController.selection(matching: backend.id)
        let vertexRegistry = VertexSelectionAbortRegistry(initialCommittedSelection: initialCommittedSelection)
        let readinessCtrl = SystemReadinessController(
            permissionMonitor: resolvedPermissionMonitor,
            speechAssets: resolvedSpeechAssets,
            availabilityProvider: availabilityProvider,
            ollamaClassifier: resolvedClassifier,
            vertexSelectionRegistry: vertexRegistry
        )

        let capturedInitialBackend = backend
        let fallbackFMBackend: @Sendable () -> any ModelBackend = {
            if capturedInitialBackend.id == .appleFoundationModels {
                return capturedInitialBackend
            }
            return DefaultUnavailableAppleFMBackend()
        }
        let resolvedStore: any ProviderConfigurationStoring = configurationStore ?? InMemoryProviderConfigurationStore()
        let resolvedBuilder: any ModelBackendBuilding = backendBuilder
            ?? DefaultOrchestratorBackendBuilder.makeSessionIsolated(appleFMFactory: fallbackFMBackend)

        self.perception = perception
        self.screenCapturer = screenCapturer
        self.postActionVerifier = postActionVerifier
        self.overlayBridge = overlayBridge
        self.contextBudgeter = contextBudgeter ?? ContextBudgeter()
        self.backend = backend
        self.motorExecutor = motorExecutor
        self.abortController = resolvedAbort
        self.permissionMonitor = resolvedPermissionMonitor
        self.speechAssets = resolvedSpeechAssets
        self.audioController = audioController ?? NoOpAudioSessionController()
        self.speechInput = speechInput
        self.speechOutput = speechOutput
        self.customInstructionStore = customInstructionStore ?? InMemoryCustomInstructionStore()
        self.hasExplicitCustomInstructionStore = (customInstructionStore != nil)
        self.hasLoadedInitialCustomInstructions = (customInstructionStore == nil)
        self.runningAppResolver = runningAppResolver ?? WorkspaceRunningApplicationResolver()
        self.vertexSelectionRegistry = vertexRegistry
        self.readinessController = readinessCtrl
        self.modelSwitchController = ModelSwitchController(
            configurationStore: resolvedStore,
            backendBuilder: resolvedBuilder
        )
        self.capabilityProber = capabilityProber
            ?? FailClosedConnectionCapabilityProber(ollamaClassifier: resolvedClassifier)
        self.evalRecorder = evalRecorder ?? DefaultInMemoryToggleEvalRecorder()
        self.hasExplicitProviderWiring = explicitWiring
        self.hasExplicitEvalRecorder = (evalRecorder != nil)
        self.hasRestoredInitialConfiguration = !explicitWiring
        self.hasLoadedPersistedEndpoints = !explicitWiring
        self.hasPendingEndpointsConvergence = false
        self.hasExplicitModelSelectionOrInjection = false
        self.hasAdoptedExplicitModelSelectionOrInjection = false
        self.selectedSpeechLocale = SystemReadinessController.normalizedLocaleIdentifier(selectedSpeechLocale)
        self.savedModelSelection = ModelSwitchController.selection(matching: backend.id)
        self.isFirstLaunchModelDefault = (backend.id == .appleFoundationModels)
        self.lastHandledAbortEpoch = resolvedAbort.currentEpoch()
        self.lastHandledHardStopAbortEpoch = resolvedAbort.latestHardStopAbortEpoch()
        self.lastCompletedHardStopAbortEpoch = resolvedAbort.latestHardStopAbortEpoch()
        self.permissionStatuses = resolvedPermissionMonitor.statuses()
        self.microphoneAuthorizationState = resolvedPermissionMonitor.microphoneAuthorizationState()
        self.hasAudioInputDevice = resolvedPermissionMonitor.hasAudioInputDevice()

        let eventsStream = resolvedAbort.events
        let initialBridgeSeq: UInt64 = 0
        let weakSelf = WeakSendableBox(self)
        if let overlayBridge {
            Task { @MainActor in
                overlayBridge.setExternalDismissHandler { dismissedID, remaining in
                    guard let coordinator = weakSelf.value else {
                        return
                    }
                    Task {
                        await coordinator.handleExternalOverlayDismissal(
                            id: dismissedID,
                            remainingAnnotations: remaining,
                            sourceBridgeSequence: initialBridgeSeq
                        )
                    }
                }
            }
        }
        Task {
            for await event in eventsStream {
                guard let coordinator = weakSelf.value else {
                    break
                }
                await coordinator.handleAbortEvent(event)
            }
        }
        if let speechInput {
            let speechStream = speechInput.events
            Task {
                for await speechEvent in speechStream {
                    guard let coordinator = weakSelf.value else {
                        break
                    }
                    await coordinator.handleSpeechInputEvent(speechEvent)
                }
            }
        }
    }

    public init(
        configurationStore: any ProviderConfigurationStoring,
        backendBuilder: any ModelBackendBuilding,
        perception: (any PerceptionCapturing)? = nil,
        contextBudgeter: (any ContextBudgeting)? = nil,
        initialBackend: (any ModelBackend)? = nil,
        motorExecutor: (any MotorExecuting)? = nil,
        abortController: (any AbortControlling)? = nil,
        permissionMonitor: PermissionMonitor? = nil,
        permissionChecker: (any PermissionChecking)? = nil,
        speechAssets: (any SpeechAssetManaging)? = nil,
        audioController: (any AudioSessionControlling)? = nil,
        selectedSpeechLocale: String = SessionCoordinator.defaultSpeechLocale,
        ollamaClassifier: (any OllamaLocalityClassifying)? = nil,
        capabilityProber: (any ConnectionCapabilityProbing)? = nil,
        evalRecorder: (any EvalRecording)? = nil,
        availabilityProvider: (any AvailabilityProviding)? = nil,
        screenCapturer: (any ScreenCapturing)? = nil,
        postActionVerifier: (any PostActionVerifying)? = nil,
        overlayBridge: MainActorOverlayBridge? = nil,
        speechInput: (any SpeechInputControlling)? = nil,
        speechOutput: (any SpeechOutputControlling)? = nil,
        customInstructionStore: (any CustomInstructionStoring)? = nil,
        runningAppResolver: (any RunningApplicationResolving)? = nil
    ) {
        self.init(
            perception: perception ?? DefaultEmptyPerceptionCapturer(),
            contextBudgeter: contextBudgeter,
            backend: initialBackend ?? DefaultUnavailableAppleFMBackend(),
            motorExecutor: motorExecutor ?? DefaultNoOpMotorExecutor(),
            abortController: abortController,
            permissionMonitor: permissionMonitor,
            permissionChecker: permissionChecker,
            speechAssets: speechAssets,
            audioController: audioController,
            selectedSpeechLocale: selectedSpeechLocale,
            configurationStore: configurationStore,
            backendBuilder: backendBuilder,
            ollamaClassifier: ollamaClassifier,
            capabilityProber: capabilityProber,
            evalRecorder: evalRecorder,
            availabilityProvider: availabilityProvider,
            screenCapturer: screenCapturer,
            postActionVerifier: postActionVerifier,
            overlayBridge: overlayBridge,
            speechInput: speechInput,
            speechOutput: speechOutput,
            customInstructionStore: customInstructionStore,
            runningAppResolver: runningAppResolver
        )
    }

    // MARK: - State & Diagnostic Inspection

    private func bumpExplicitStopGeneration() {
        explicitStopGeneration &+= 1
        let updated = explicitStopGeneration
        explicitStopGenerationLock.withLock { $0 = updated }
    }

    private func currentStopBarrier() -> StopBarrierSnapshot {
        StopBarrierSnapshot(
            explicitStopGen: explicitStopGeneration,
            hardStopAbortEpoch: abortController.latestHardStopAbortEpoch()
        )
    }

    private func isStopBarrierCurrent(_ snapshot: StopBarrierSnapshot) -> Bool {
        explicitStopGeneration == snapshot.explicitStopGen
            && abortController.latestHardStopAbortEpoch() == snapshot.hardStopAbortEpoch
    }

    private func hasPendingOrInFlightHardStop(
        upTo barrier: StopBarrierSnapshot,
        ignoreExplicitStopGen: UInt64? = nil,
        includeExplicitStops: Bool = true
    ) -> Bool {
        if includeExplicitStops,
           inFlightExplicitStopGenerations.contains(where: { $0 != ignoreExplicitStopGen }) {
            return true
        }
        if barrier.hardStopAbortEpoch > 0 {
            if lastHandledHardStopAbortEpoch < barrier.hardStopAbortEpoch
                || lastCompletedHardStopAbortEpoch < barrier.hardStopAbortEpoch
                || inFlightHardStopAbortEpochs.values.contains(where: { $0 <= barrier.hardStopAbortEpoch }) {
                return true
            }
        }
        return false
    }

    private func resolveAndValidateStopBarrier(
        _ expectedStopBarrier: StopBarrierSnapshot?,
        drainPendingHardStop: Bool = true
    ) async -> StopBarrierSnapshot? {
        if let expectedStopBarrier {
            guard isStopBarrierCurrent(expectedStopBarrier) else {
                return nil
            }
        }
        let barrier = expectedStopBarrier ?? currentStopBarrier()
        if drainPendingHardStop && hasPendingOrInFlightHardStop(upTo: barrier) {
            let drained = await drainPendingAbortEventsIfNeeded(targetEpoch: barrier.hardStopAbortEpoch)
            guard drained,
                  isStopBarrierCurrent(barrier),
                  !hasPendingOrInFlightHardStop(upTo: barrier) else {
                return nil
            }
        }
        return barrier
    }

    private func isTurnStillValid(
        token: AbortToken,
        expectedTurnGeneration: UInt64,
        expectedStopBarrier: StopBarrierSnapshot
    ) -> Bool {
        !token.isAborted
            && turnGeneration == expectedTurnGeneration
            && isStopBarrierCurrent(expectedStopBarrier)
    }

    private func advancePastContiguousReceivedIgnoredLegacyEpochs() {
        while receivedIgnoredLegacyInternalEpochs.contains(lastHandledAbortEpoch &+ 1) {
            lastHandledAbortEpoch &+= 1
            receivedIgnoredLegacyInternalEpochs.remove(lastHandledAbortEpoch)
            ignoredInternalAbortEpochs.remove(lastHandledAbortEpoch)
        }
        ignoredInternalAbortEpochs = ignoredInternalAbortEpochs.filter { $0 > lastHandledAbortEpoch }
        receivedIgnoredLegacyInternalEpochs = receivedIgnoredLegacyInternalEpochs.filter { $0 > lastHandledAbortEpoch }
    }

    public nonisolated func currentExplicitStopGenerationNonisolated() -> UInt64 {
        explicitStopGenerationLock.withLock { $0 }
    }

    public nonisolated func currentHardStopAbortEpochNonisolated() -> UInt64 {
        abortController.latestHardStopAbortEpoch()
    }

    internal func stopSessionReturningBarrier() async -> ExplicitStopOutcome {
        await performExplicitStop(branch: .ownSurfaceHUDStop)
    }

    public func currentState() -> SessionState {
        state
    }

    public func currentInputModality() -> InputModality {
        inputModality
    }

    public func isMicrophoneMuted() -> Bool {
        isMicMuted
    }

    public func currentComposerTypingState() -> ComposerTypingState {
        composerTypingState
    }

    public func currentActionSpeedProfile() -> ActionSpeedProfile {
        actionSpeedProfile
    }

    public func currentProvenanceBadge() async -> ProvenanceBadge {
        await restorePersistedConfigurationIfNeeded()
        return provenanceBadge
    }

    public func currentTranscriptEntries() -> [TranscriptEntry] {
        transcriptStore.entries
    }

    public func currentTurnInspectorEntries() -> [TurnInspectorEntry] {
        turnInspectorBuffer.entries
    }

    public func currentPermissionStatuses() -> [PermissionKind: Bool] {
        permissionStatuses
    }

    public func currentMicrophoneAuthorizationState() -> MicrophoneAuthorizationState {
        microphoneAuthorizationState
    }

    public func currentIsTTSSpeaking() -> Bool {
        isTTSSpeaking
    }

    public func currentLastAudioDiagnosticNotice() -> String? {
        lastAudioDiagnosticNotice
    }

    public func currentSpeechPackInstallProgressByLocale() -> [String: SpeechLocaleInstallProgress] {
        speechPackInstallProgressByLocale
    }

    public func currentSpeculativePreviewRing() -> SpeculativePreviewRing? {
        activeSpeculativePreviewRing
    }

    public func currentSpeculativePhase1State() -> SpeculativePhase1State {
        speculativeEngine.phase1State
    }

    public func currentCustomInstructionRules() async -> [CustomInstructionRule] {
        await restoreCustomInstructionsIfNeeded()
        return customInstructionRules
    }

    public func currentCustomInstructionBudget() async -> CustomInstructionBudgetSnapshot {
        await restoreCustomInstructionsIfNeeded()
        return customInstructionBudget
    }

    public func currentCustomInstructionValidationMessage() async -> String? {
        await restoreCustomInstructionsIfNeeded()
        return customInstructionValidationMessage
    }

    public func currentStalePostCorrectionActionCount() -> Int {
        stalePostCorrectionActionCount
    }

    public func currentActiveTaskGoalSummary() -> String? {
        activeTaskGoalSummary
    }

    public func currentSavedModelSelection() async -> SavedModelSelection {
        await restorePersistedConfigurationIfNeeded()
        return savedModelSelection
    }

    public func isUsingFirstLaunchModelDefault() async -> Bool {
        await restorePersistedConfigurationIfNeeded()
        return isFirstLaunchModelDefault
    }

    public func currentEndpointConfigurations() async -> [EndpointConfiguration] {
        await restorePersistedConfigurationIfNeeded()
        return endpointConfigurations
    }

    public func currentOllamaLocalityStatuses() async -> [UUID: OllamaLocalityStatus] {
        await restorePersistedConfigurationIfNeeded()
        return ollamaLocalityStatuses
    }

    public func currentConnectionProbeResults() -> [UUID: ConnectionProbeResult] {
        latestConnectionProbeResults
    }

    public func currentKeychainPersistenceMode() async -> KeychainPersistenceMode {
        await restorePersistedConfigurationIfNeeded()
        return keychainPersistenceMode
    }

    public func currentSummonShortcut() -> KeyboardShortcutSpec {
        summonShortcut
    }

    public func currentInitialInputModalityPreference() -> InputModality {
        initialInputModalityPreference
    }

    public func currentSelectedSpeechLocale() -> String {
        selectedSpeechLocale
    }

    public func currentTTSPreferences() -> (voiceID: String?, rate: Float, muted: Bool) {
        (ttsVoiceIdentifier, ttsRate, isTTSMuted)
    }

    public func currentAppearanceMode() -> AppearanceMode {
        appearanceMode
    }

    public func currentHUDSnapCorner() -> HUDSnapCorner {
        hudSnapCorner
    }

    public func currentEvalJSONLLoggingEnabled() -> Bool {
        isEvalJSONLLoggingEnabled
    }

    public func currentLatestObservationSnapshot() -> ObservationSnapshot? {
        latestObservationSnapshot
    }

    public func currentActiveAnnotations() -> [ResolvedAnnotationItem] {
        activeAnnotations
    }

    public func currentCaptureSamplingMode() -> CaptureStreamSamplingMode {
        lastAppliedSamplingMode
    }

    internal func setOnAfterOverlayBridgeSnapshotReadForTesting(_ hook: (@Sendable () async -> Void)?) {
        onAfterOverlayBridgeSnapshotReadForTesting = hook
    }

    internal func setOnAfterSpeculativePreviewSetForTesting(_ hook: (@Sendable (SpeculativePreviewTarget?) async -> Void)?) {
        onAfterSpeculativePreviewSetForTesting = hook
    }

    internal func setOnWaitingForPersistedEndpointsLoadForTesting(_ hook: (@Sendable () -> Void)?) {
        onWaitingForPersistedEndpointsLoadForTesting = hook
    }

    internal func setOnAfterReconcileBarrierVersionCheckForTesting(_ hook: (@Sendable () async -> Void)?) {
        onAfterReconcileBarrierVersionCheckForTesting = hook
    }

    internal func setOnAfterReconcileEntryVersionCheckForTesting(_ hook: (@Sendable () async -> Void)?) {
        onAfterReconcileEntryVersionCheckForTesting = hook
    }

    internal func setNowTicksProviderForTesting(_ provider: @escaping @Sendable () -> UInt64) {
        nowTicksProvider = provider
    }

    internal func lastCompletedHardStopAbortEpochForTesting() -> UInt64 {
        lastCompletedHardStopAbortEpoch
    }

    internal func setAbortDrainTimeoutForTesting(_ duration: Duration) {
        abortDrainTimeoutDuration = duration
    }

    internal func lastExplicitStopPostDrainObservationForTesting() -> ExplicitStopPostDrainObservation? {
        lastExplicitStopPostDrainObservation
    }

    public func setOverlayBridge(_ bridge: MainActorOverlayBridge?) async {
        let previousBridge = self.overlayBridge
        self.overlayBridge = bridge
        overlayBridgeSequence &+= 1
        let myBridgeSeq = overlayBridgeSequence
        overlayPresentationGeneration &+= 1
        let myOverlayGen = overlayPresentationGeneration
        previewPresentationGeneration &+= 1
        let myPreviewGen = previewPresentationGeneration
        lastCommittedAnnotationPayload = nil
        if bridge == nil {
            activeAnnotations = []
            hasActiveOverlays = false
            activeSpeculativePreviewRing = nil
        }
        if let previousBridge, previousBridge !== bridge {
            await previousBridge.setExternalDismissHandler(nil)
        }
        guard overlayBridgeSequence == myBridgeSeq else {
            return
        }
        if let bridge {
            let weakSelf = WeakSendableBox(self)
            let snapshot = await bridge.attachAndReadStateSnapshot { dismissedID, remaining in
                guard let coordinator = weakSelf.value else {
                    return
                }
                Task {
                    await coordinator.handleExternalOverlayDismissal(
                        id: dismissedID,
                        remainingAnnotations: remaining,
                        sourceBridgeSequence: myBridgeSeq
                    )
                }
            }
            if let hook = onAfterOverlayBridgeSnapshotReadForTesting {
                onAfterOverlayBridgeSnapshotReadForTesting = nil
                await hook()
            }
            guard overlayBridgeSequence == myBridgeSeq else {
                return
            }
            if overlayPresentationGeneration == myOverlayGen {
                overlayPresentationGeneration &+= 1
                lastCommittedAnnotationPayload = nil
                self.activeAnnotations = snapshot.activeAnnotations
                self.hasActiveOverlays = !snapshot.activeAnnotations.isEmpty
            }
            if previewPresentationGeneration == myPreviewGen {
                previewPresentationGeneration &+= 1
                self.activeSpeculativePreviewRing = snapshot.speculativePreviewRing
            }
        }
        publishProjection()
    }

    public func currentSnapshotEpoch() -> UInt64 {
        snapshotEpochCounter
    }

    public func lastSystemReadinessSnapshot() -> SystemReadinessSnapshot? {
        latestReadinessSnapshot
    }

    public func currentPlanRevision() -> UInt64 {
        planRevision
    }

    public func lateStreamDeltasRejected() -> Int {
        lateStreamDeltasRejectedCount
    }

    public func lateStreamDeltasExecuted() -> Int {
        lateStreamDeltasExecutedCount
    }

    public func lastAbortEvent() -> AbortEvent? {
        lastObservedAbortEvent
    }

    public func currentProjectionRevision() -> UInt64 {
        projectionRevision
    }

    public func projection() async -> SessionCoordinatorProjection {
        await restorePersistedConfigurationIfNeeded()
        return makeProjectionSnapshot()
    }

    public func registerProjectionContinuation(
        id: UUID = UUID(),
        continuation: AsyncStream<SessionCoordinatorProjection>.Continuation
    ) async {
        await restorePersistedConfigurationIfNeeded()
        projectionContinuations[id] = continuation
        let weakSelf = WeakSendableBox(self)
        continuation.onTermination = { _ in
            guard let coordinator = weakSelf.value else {
                return
            }
            Task {
                await coordinator.removeProjectionContinuation(id: id)
            }
        }
        continuation.yield(makeProjectionSnapshot())
    }

    private func removeProjectionContinuation(id: UUID) {
        projectionContinuations.removeValue(forKey: id)
    }

    public func flushPendingCancellations() async {
        let tasks = pendingBackendCancellations.values.map(\.task)
        for task in tasks {
            await task.value
        }
    }

    // MARK: - Volatile Transcript & Backend Configuration Seams

    public func recordVolatileUserSpeech(_ text: String, turnID: UUID? = nil) {
        transcriptStore.upsertVolatileUserText(
            text,
            turnID: turnID,
            modality: inputModality
        )
        publishProjection()
    }

    public func setModelBackend(_ newBackend: any ModelBackend) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(nil) else {
            return
        }
        let targetSelection = ModelSwitchController.selection(matching: newBackend.id)
        let directIntentSeq = vertexSelectionRegistry.beginDirectSelectionIntent(targetSelection)
        defer {
            vertexSelectionRegistry.endSelectionIntent(seq: directIntentSeq)
        }
        let preSwitchState = state
        let wasTurnInFlight = (preSwitchState == .thinking || preSwitchState == .acting)
        let wasActiveOrPaused = wasTurnInFlight || preSwitchState.isPaused
        let outgoingBackend = backend
        var hadComposerHold = false
        var detachedVoiceSession: DetachedVoiceSessionForTeardown? = nil
        var preCutoffCancelTask: Task<Void, Never>? = nil
        var cutoffPlaybackID: UUID? = nil

        if wasActiveOrPaused {
            detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
            let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
            advancePastContiguousReceivedIgnoredLegacyEpochs()
            lastObservedAbortEvent = abortEvent
            abortController.setActingState(false)
            turnGeneration &+= 1
            planRevision &+= 1
            preCutoffCancelTask = spawnBackendCancellation(for: outgoingBackend)
            hadComposerHold = composerTypingState.holdsMotor
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            discardAllUnfinalizedAssistantPreviews()
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            cutoffPlaybackID = activeTTSPlaybackID
            cancelLocalTTSStateSynchronously()
        }

        let expectedTurnGenAfterPreCutoff = turnGeneration
        let expectedStateGenAfterPreCutoff = stateTransitionGeneration
        let preCutoffStateForReconcile: SessionState = wasActiveOrPaused ? .paused(.modelChanged) : preSwitchState
        let cutoffTTSGen = ttsPlaybackGeneration

        modelSwitchSequence &+= 1
        let switchGeneration = modelSwitchSequence
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        if hadComposerHold {
            await motorExecutor.setComposerMotorHold(false)
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                if let detachedVoiceSession {
                    await completeVoiceSessionTeardown(detachedVoiceSession)
                }
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                )
                return
            }
        }
        if wasActiveOrPaused {
            retireCurrentSpeechSession()
            if turnGeneration == expectedTurnGenAfterPreCutoff && stateTransitionGeneration == expectedStateGenAfterPreCutoff {
                await clearSpeculativePreviewIfNeeded()
            }
            if let detachedVoiceSession {
                await completeVoiceSessionTeardown(detachedVoiceSession)
            }
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                )
                return
            }
            await stopTTSIfStillMatching(
                expectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                expectedTTSGeneration: cutoffTTSGen,
                expectedPlaybackID: cutoffPlaybackID
            )
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                )
                return
            }
            if let preCutoffCancelTask {
                await preCutoffCancelTask.value
            }
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                )
                return
            }
        } else {
            retireCurrentSpeechSession()
            await clearSpeculativePreviewIfNeeded()
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                )
                return
            }
        }

        hasExplicitModelSelectionOrInjection = true
        let injectionSnapshot = await modelSwitchController.recordDirectBackendInjection(
            newBackend,
            readinessController: readinessController,
            operationSequence: switchGeneration
        )
        let inferredSelection = ModelSwitchController.selection(matching: newBackend.id)
        let rawBadge = await newBackend.provenance(
            activeCustomRuleCount: activeCustomRules.count,
            imageAttached: false
        )
        let injectedBackendOllamaRoute = await (newBackend as? any OllamaLocalitySynchronizing)?.ollamaRouteDescriptor()

        guard switchGeneration == modelSwitchSequence else {
            let needsReconcile: Bool
            if injectionSnapshot.controllerStateVersion > adoptedControllerStateVersion {
                needsReconcile = true
            } else {
                needsReconcile = await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion
            }
            if needsReconcile {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                )
            }
            return
        }
        guard injectionSnapshot.applied
            && injectionSnapshot.controllerStateVersion > adoptedControllerStateVersion else {
            if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                )
            }
            return
        }

        let preCommitEndpoints = endpointConfigurations
        let preCommitKeyRevisions = adoptedEndpointKeyRevisions
        let preCommitActiveEndpoint = activeAdoptedEndpointConfig
        let preCommitActiveKeyRevision = activeAdoptedEndpointActiveOriginKeyRevision()
        let preCommitDirectInjectedToken = adoptedDirectInjectedBackendToken
        let outgoingBackendBeforeCommit = backend

        hasAdoptedExplicitModelSelectionOrInjection = true
        hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints || injectionSnapshot.hasLoadedPersistedEndpoints
        adoptEndpointsConvergenceState(
            hasPending: injectionSnapshot.hasPendingEndpointsConvergence,
            sequence: injectionSnapshot.endpointsConvergenceSequence
        )
        hasRestoredInitialConfiguration = hasLoadedPersistedEndpoints
        adoptedControllerStateVersion = injectionSnapshot.controllerStateVersion
        adoptedSelectionStateVersion = max(adoptedSelectionStateVersion, injectionSnapshot.selectionStateVersion)
        adoptedDirectInjectedBackendToken = injectionSnapshot.directInjectedBackendToken
        endpointConfigurations = injectionSnapshot.endpoints
        adoptedEndpointKeyRevisions = injectionSnapshot.endpointKeyRevisions
        adoptedEndpointActiveOriginKeyRevisions = injectionSnapshot.endpointActiveOriginKeyRevisions
        if let mode = injectionSnapshot.keychainPersistenceMode {
            adoptKeychainPersistenceMode(
                mode,
                observationSequence: injectionSnapshot.keychainModeObservationSequence
            )
        }
        if let freshLocalities = injectionSnapshot.ollamaLocalityStatuses {
            mergeOllamaLocalities(
                freshLocalities,
                for: injectionSnapshot.endpoints,
                observationSequences: injectionSnapshot.ollamaLocalityObservationSequences,
                previousEndpoints: preCommitEndpoints
            )
        } else {
            let prevByID = Dictionary(uniqueKeysWithValues: preCommitEndpoints.map { ($0.id, $0) })
            let newByID = Dictionary(uniqueKeysWithValues: injectionSnapshot.endpoints.map { ($0.id, $0) })
            var changedIDs = Set(prevByID.keys).symmetricDifference(newByID.keys)
            for (id, ep) in newByID where prevByID[id] != ep {
                changedIDs.insert(id)
            }
            for id in changedIDs {
                if ollamaLocalityStatuses.removeValue(forKey: id) != nil,
                   savedModelSelection == .configuredEndpoint(endpointID: id) {
                    activeOllamaLocalityRevision &+= 1
                }
                latestAdoptedOllamaLocalitySequenceByEndpointID[id] = readinessController.allocateLocalityObservationSequence()
            }
        }
        invalidateConnectionProbesForEndpointDiffs(
            previousEndpoints: preCommitEndpoints,
            newEndpoints: injectionSnapshot.endpoints,
            previousKeyRevisions: preCommitKeyRevisions,
            newKeyRevisions: injectionSnapshot.endpointKeyRevisions
        )
        self.backend = newBackend
        self.activeBackendOllamaRoute = (newBackend is any OllamaLocalitySynchronizing) ? .some(injectedBackendOllamaRoute) : nil
        self.activeBackendIndependentExternalOllamaReport = nil
        self.latestAdoptedBackendReadinessSequence = 0
        self.savedModelSelection = inferredSelection
        for bumpedID in vertexSelectionRegistry.commitSelection(inferredSelection, upToSeq: directIntentSeq) {
            connectionProbeSequenceByEndpointID[bumpedID, default: 0] &+= 1
        }
        self.activeAdoptedEndpointConfig = Self.matchingEndpoint(
            for: inferredSelection,
            in: injectionSnapshot.endpoints
        )
        self.isFirstLaunchModelDefault = false
        let syncedRawBadge = syncingBadgeWithLiveCustomInstructionCount(rawBadge)
        self.rawProvenanceBadge = syncedRawBadge
        self.provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
            syncedRawBadge,
            selection: inferredSelection,
            endpoints: injectionSnapshot.endpoints,
            imageAttached: false
        )
        modelConfigRevision &+= 1
        readinessRefreshGeneration &+= 1
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        let currentBarrier = currentStopBarrier()
        let activeStopOrHardStopPending = hasPendingOrInFlightHardStop(upTo: currentBarrier)
        let barrierChangedSinceStart = !isStopBarrierCurrent(myStopBarrier)
            || hasPendingOrInFlightHardStop(upTo: myStopBarrier)
        let newActiveKeyRevision = Self.activeEndpointKeyRevision(
            for: inferredSelection,
            in: injectionSnapshot.endpointActiveOriginKeyRevisions
        )
        let didBackendOrExecutionChange = Self.backendsDiffer(outgoingBackendBeforeCommit, newBackend)
            || (preCommitDirectInjectedToken != injectionSnapshot.directInjectedBackendToken)
            || (preCommitActiveEndpoint != activeAdoptedEndpointConfig)
            || (preCommitActiveKeyRevision != newActiveKeyRevision)
        let effectiveStopBarrier: StopBarrierSnapshot
        if barrierChangedSinceStart {
            if !activeStopOrHardStopPending
                && (state == .thinking || state == .acting)
                && didBackendOrExecutionChange {
                effectiveStopBarrier = currentBarrier
            } else {
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                    )
                    return
                }
                await syncActiveBackendOllamaLocalityIfNeeded()
                await syncCaptureSamplingMode()
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                    )
                    return
                }
                if switchGeneration == modelSwitchSequence,
                   adoptedControllerStateVersion == injectionSnapshot.controllerStateVersion {
                    publishProjection()
                }
                return
            }
        } else {
            effectiveStopBarrier = myStopBarrier
        }

        var reconcileBaseline = (
            state: preCutoffStateForReconcile,
            turnGen: expectedTurnGenAfterPreCutoff,
            stateGen: expectedStateGenAfterPreCutoff
        )
        if state == .thinking || state == .acting {
            let lateDetachedVoiceSession = beginVoiceSessionTeardownSynchronously()
            let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
            advancePastContiguousReceivedIgnoredLegacyEpochs()
            lastObservedAbortEvent = abortEvent
            abortController.setActingState(false)
            turnGeneration &+= 1
            planRevision &+= 1
            let lateCancelTask = spawnBackendCancellation(for: outgoingBackendBeforeCommit)
            let cutoffTurnGen = turnGeneration
            let lateHadComposerHold = composerTypingState.holdsMotor
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            discardAllUnfinalizedAssistantPreviews()
            state = .paused(.modelChanged)
            let cutoffStateGen = stateTransitionGeneration
            reconcileBaseline = (state: .paused(.modelChanged), turnGen: cutoffTurnGen, stateGen: cutoffStateGen)
            requiresFreshObservationOnResume = true
            let cutoffPlaybackID = activeTTSPlaybackID
            cancelLocalTTSStateSynchronously()
            let cutoffTTSGen = ttsPlaybackGeneration
            retireCurrentSpeechSession()
            if lateHadComposerHold {
                await motorExecutor.setComposerMotorHold(false)
                guard isStopBarrierCurrent(effectiveStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                    && switchGeneration == modelSwitchSequence
                    && adoptedControllerStateVersion == injectionSnapshot.controllerStateVersion else {
                    await completeVoiceSessionTeardown(lateDetachedVoiceSession)
                    if switchGeneration == modelSwitchSequence,
                       await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        await reconcileLateCommittedControllerState(
                            stopBarrier: myStopBarrier,
                            expectedModelSwitchSequence: switchGeneration,
                            initialPreOpState: reconcileBaseline.state,
                            initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                            initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                        )
                    }
                    return
                }
            }
            if turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen {
                await clearSpeculativePreviewIfNeeded()
            }
            await completeVoiceSessionTeardown(lateDetachedVoiceSession)
            guard isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && switchGeneration == modelSwitchSequence
                && adoptedControllerStateVersion == injectionSnapshot.controllerStateVersion else {
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
            await stopTTSIfStillMatching(
                expectedTurnGeneration: cutoffTurnGen,
                expectedTTSGeneration: cutoffTTSGen,
                expectedPlaybackID: cutoffPlaybackID
            )
            guard isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && switchGeneration == modelSwitchSequence
                && adoptedControllerStateVersion == injectionSnapshot.controllerStateVersion else {
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
            await lateCancelTask.value
            guard isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && switchGeneration == modelSwitchSequence
                && adoptedControllerStateVersion == injectionSnapshot.controllerStateVersion else {
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
            guard turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen else {
                let postTeardownStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                    return
                }
                guard isStopBarrierCurrent(effectiveStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                    && switchGeneration == modelSwitchSequence
                    && adoptedControllerStateVersion == injectionSnapshot.controllerStateVersion
                    && stateTransitionGeneration == postTeardownStateGen else {
                    return
                }
                publishProjection()
                return
            }
        } else if wasActiveOrPaused
            && turnGeneration == expectedTurnGenAfterPreCutoff
            && stateTransitionGeneration == expectedStateGenAfterPreCutoff {
            self.state = .paused(.modelChanged)
            self.requiresFreshObservationOnResume = true
            reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
        } else if state.isPaused || state == .stopped {
            // Preserve newer paused or stopped state untouched while keeping updated backend config.
        } else {
            reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
        }

        let writtenStateGen = stateTransitionGeneration
        await syncActiveBackendOllamaLocalityIfNeeded()
        await syncCaptureSamplingMode()
        if switchGeneration == modelSwitchSequence,
           adoptedControllerStateVersion == injectionSnapshot.controllerStateVersion,
           isStopBarrierCurrent(effectiveStopBarrier),
           !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier),
           stateTransitionGeneration == writtenStateGen {
            publishProjection()
        }
        if switchGeneration == modelSwitchSequence,
           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
            await reconcileLateCommittedControllerState(
                stopBarrier: myStopBarrier,
                expectedModelSwitchSequence: switchGeneration,
                initialPreOpState: reconcileBaseline.state,
                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
            )
        }
    }

    // MARK: - M1a & M2 Turn Loop & Commands

    public func submitUserText(
        _ text: String,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        if let prepared = await prepareUserTextTurn(text, expectedStopBarrier: expectedStopBarrier) {
            await runPreparedTurn(prepared)
        }
    }

    internal func prepareUserTextTurn(
        _ text: String,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async -> PreparedCoordinatorTurn? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return nil
        }
        turnGeneration &+= 1
        let generation = turnGeneration

        await restorePersistedConfigurationIfNeeded()
        guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }

        // R12-B7: Determine in-flight status and expire the old turn's AbortToken synchronously
        // BEFORE releasing composer motor hold so a waking motor step observes isAborted == true.
        let wasTurnInFlight = (state == .thinking || state == .acting)
        let outgoingBackend = backend
        var preCutoffCancelTask: Task<Void, Never>? = nil
        if wasTurnInFlight {
            silentBumpAbortEpoch()
            abortController.setActingState(false)
            preCutoffCancelTask = spawnBackendCancellation(for: outgoingBackend)
        }

        // Submitting from the composer releases any composer-typing motor hold and replans cleanly.
        if composerTypingState.holdsMotor {
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            await motorExecutor.setComposerMotorHold(false)
            guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }
        } else if wasTurnInFlight {
            resumeAllComposerHoldWaiters()
        }

        retireCurrentSpeechSession()
        await clearSpeculativePreviewIfNeeded()
        guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }

        if wasTurnInFlight {
            await stopAllTTSImmediately()
            guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }
            if let preCutoffCancelTask {
                await preCutoffCancelTask.value
            }
            guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }
        } else if isTTSSpeaking {
            await stopAllTTSImmediately()
            guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }
        }

        planRevision &+= 1
        stalePostCorrectionActionCount = 0
        countedStaleMotorStepIndices.removeAll()
        activeCorrectionPreEpoch = nil
        activeCorrectionTriggerTicks = nil
        activeCorrectionUtteranceID = nil
        isExecutingMidTaskCorrection = false
        activeTaskGoalSummary = trimmed
        interruptedTurnMinStepIndex = stepCounter + 1
        lastSpokenReplyTextInTurn = nil

        let turnID = UUID()
        transcriptStore.recordFinalUserText(
            trimmed,
            turnID: turnID,
            modality: inputModality
        )

        // DESIGN.md §1.4 Q3 & §8.2 T3 Trial A: handle "注釈を消して" / "clear annotations" locally
        // with zero target mutations, zero model turns, and zero motor dispatches.
        if VisualTurnPolicy.isClearAnnotationsCommand(trimmed, hasActiveOverlays: hasActiveOverlays) {
            pendingResumeUtterance = nil
            requiresFreshObservationOnResume = false
            let myBridgeSeq = overlayBridgeSequence
            overlayPresentationGeneration &+= 1
            let myOverlayGen = overlayPresentationGeneration
            previewPresentationGeneration &+= 1
            let myPreviewGen = previewPresentationGeneration
            lastCommittedAnnotationPayload = nil
            if let overlayBridge {
                await overlayBridge.clearAll()
            }
            if overlayBridgeSequence == myBridgeSeq && overlayPresentationGeneration == myOverlayGen {
                activeAnnotations.removeAll()
                hasActiveOverlays = false
            }
            if overlayBridgeSequence == myBridgeSeq && previewPresentationGeneration == myPreviewGen {
                activeSpeculativePreviewRing = nil
                speculativeEngine.recordRenderedPreviewRing(nil)
            }
            guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else {
                publishProjection()
                return nil
            }
            let reply = Self.prefersJapaneseText(for: trimmed, localeIdentifier: selectedSpeechLocale)
                ? "注釈を消去しました。"
                : "Cleared annotations."
            transcriptStore.recordFinalAssistantReply(
                reply,
                turnID: turnID,
                modality: inputModality
            )
            if state == .thinking || state == .acting || state == .stopped {
                guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }
                await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
                guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }
            }
            await syncCaptureSamplingMode()
            guard turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else { return nil }
            publishProjection()
            return nil
        }

        pendingResumeUtterance = trimmed
        publishProjection()

        return PreparedCoordinatorTurn(
            userUtterance: trimmed,
            turnID: turnID,
            generation: generation,
            expectedStopBarrier: myStopBarrier
        )
    }

    internal func runPreparedTurn(_ prepared: PreparedCoordinatorTurn) async {
        await executeTurnPipeline(
            userUtterance: prepared.userUtterance,
            turnID: prepared.turnID,
            generation: prepared.generation,
            expectedStopBarrier: prepared.expectedStopBarrier
        )
    }

    public func setComposerFocusAndTypingHold(
        isFocused: Bool,
        hasActiveTyping: Bool,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        let updated = ComposerTypingState(
            isFocused: isFocused,
            hasMarkedText: false,
            hasActiveTyping: hasActiveTyping
        )
        let previousHold = composerTypingState.holdsMotor
        composerTypingState = updated
        let nextHold = updated.holdsMotor

        // Never transitions `.acting` into `.paused(.manualTakeover)`.
        if previousHold != nextHold {
            await motorExecutor.setComposerMotorHold(nextHold)
            if !nextHold {
                resumeAllComposerHoldWaiters()
            }
        }
        publishProjection()
    }

    public func toggleInputModality(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        switch inputModality {
        case .text:
            await activateVoiceModality(isUserInitiated: true, expectedStopBarrier: myStopBarrier)
        case .voice:
            await performSwitchToTextModality(expectedStopBarrier: myStopBarrier)
        }
    }

    public func switchToTextModality(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        await performSwitchToTextModality(expectedStopBarrier: myStopBarrier)
    }

    private func performSwitchToTextModality(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        let myStopBarrier = expectedStopBarrier ?? currentStopBarrier()
        let myVoiceGen = advanceVoiceActivationGeneration(invalidatingSelf: true)
        voiceListeningIntentActive = false
        activeSpeechInputSessionID = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        activeVoiceSessionStopBarrier = nil
        pendingVoiceLocaleSwitchOnListening = nil
        desiredModalityAfterPermissionGrant = nil
        retireCurrentSpeechSession()
        await clearSpeculativePreviewIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return }
        inputModality = .text
        isMicMuted = false
        if let speechInput {
            await speechInput.stopListening(cancellingSessionIDsUpTo: myVoiceGen)
            if voiceActivationGeneration == myVoiceGen {
                lastUnstoppedSpeechInputSessionID = nil
            }
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return }
        }
        await audioController.stopListening()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return }
        await stopAllTTSImmediately()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return }

        switch state {
        case .listening, .muted, .stopped, .paused(.speechAssetMissing):
            state = .idle
        case .paused(.permissionRevoked(.microphone)):
            state = .idle
        default:
            break
        }
        await syncCaptureSamplingMode()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return }
        publishProjection()
    }

    public func setMicMuted(
        _ muted: Bool,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        let myActivationGen = advanceVoiceActivationGeneration(invalidatingSelf: muted)
        voiceListeningIntentActive = !muted
        activeSpeechInputSessionID = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        activeVoiceSessionStopBarrier = nil
        pendingVoiceLocaleSwitchOnListening = nil
        if muted {
            isMicMuted = true
            retireCurrentSpeechSession()
            await clearSpeculativePreviewIfNeeded()
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
            if let speechInput {
                await speechInput.setMicrophoneMuted(true)
                guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
                await speechInput.stopListening(cancellingSessionIDsUpTo: myActivationGen)
                if voiceActivationGeneration == myActivationGen {
                    lastUnstoppedSpeechInputSessionID = nil
                }
                guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
            }
            await audioController.setMicrophoneMuted(true)
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
            await audioController.stopListening()
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
            await stopAllTTSImmediately()
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
            if state == .listening {
                state = .muted
            }
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
            publishProjection()
            return
        }

        let allowsUnmuteFromCurrentState: Bool
        switch state {
        case .paused(.speechAssetMissing), .paused(.permissionRevoked(.microphone)):
            allowsUnmuteFromCurrentState = true
        case .paused:
            allowsUnmuteFromCurrentState = false
        default:
            allowsUnmuteFromCurrentState = true
        }
        if !allowsUnmuteFromCurrentState {
            voiceListeningIntentActive = false
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return }
            await syncCaptureSamplingMode()
            return
        }

        let stateGuard = VoiceActivationStateGuard(
            entryState: state,
            entryTurnGeneration: turnGeneration,
            entryStateTransitionGeneration: stateTransitionGeneration,
            requiredPausedReasonToClear: nil
        )
        // Explicit user-initiated unmute prompts once iff `.notDetermined`, never prompts on `.denied`/`.restricted`.
        guard await ensureMicrophoneAuthorizedForVoiceActivation(
            isUserInitiated: true,
            expectedActivationGeneration: myActivationGen,
            expectedStopBarrier: myStopBarrier,
            stateGuard: stateGuard
        ) else {
            return
        }
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return
        }

        let activeSpeechAssets = effectiveSpeechAssets
        let supported = await activeSpeechAssets.supportedLocales()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return
        }
        supportedSpeechLocales = supported

        let installed = await activeSpeechAssets.installedLocales()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return
        }
        installedSpeechLocales = installed

        guard SpeechReadinessProbe.containsLocale(selectedSpeechLocale, in: installedSpeechLocales) else {
            let missingLocale = selectedSpeechLocale
            let canWriteMissingPause = canStillTransitionVoiceActivationState(stateGuard, forFailure: true)
            voiceListeningIntentActive = false
            activeSpeechInputSessionID = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = nil
            if canWriteMissingPause {
                state = .paused(.speechAssetMissing(localeIdentifier: missingLocale))
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return }
            await syncCaptureSamplingMode()
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return }
            if canWriteMissingPause {
                publishProjection()
            }
            return
        }

        let startedLocale = selectedSpeechLocale
        pendingVoiceActivationContext = (
            generation: myActivationGen,
            stopBarrier: myStopBarrier,
            stateGuard: stateGuard,
            targetLocale: SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale)
        )
        defer {
            if pendingVoiceActivationContext?.generation == myActivationGen {
                pendingVoiceActivationContext = nil
            }
        }

        guard await startSpeechInputListeningFailClosed(
            localeIdentifier: startedLocale,
            expectedActivationGeneration: myActivationGen,
            expectedStopBarrier: myStopBarrier,
            stateGuard: stateGuard
        ) else {
            return
        }
        guard activeSpeechInputSessionID == myActivationGen,
              activeSpeechInputSessionReady,
              voiceActivationGeneration == myActivationGen,
              voiceListeningIntentActive,
              isStopBarrierCurrent(myStopBarrier) else {
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            return
        }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return
        }

        await audioController.setMicrophoneMuted(false)
        guard activeSpeechInputSessionID == myActivationGen,
              activeSpeechInputSessionReady,
              voiceActivationGeneration == myActivationGen,
              voiceListeningIntentActive,
              isStopBarrierCurrent(myStopBarrier) else {
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            return
        }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return
        }
        await audioController.startListening(localeIdentifier: startedLocale)
        guard activeSpeechInputSessionID == myActivationGen,
              activeSpeechInputSessionReady,
              voiceActivationGeneration == myActivationGen,
              voiceListeningIntentActive,
              isStopBarrierCurrent(myStopBarrier) else {
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            return
        }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return
        }
        activeAudioControllerLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale)

        inputModality = .voice
        isMicMuted = false
        switch state {
        case .muted, .stopped, .idle, .paused(.speechAssetMissing):
            state = .listening
        case .paused(.permissionRevoked(.microphone)):
            desiredModalityAfterPermissionGrant = nil
            state = .listening
        default:
            break
        }
        if pendingVoiceActivationContext?.generation == myActivationGen {
            pendingVoiceActivationContext = nil
        }
        if SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale)
            != SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale) {
            activeSpeechInputSessionRequiresLocaleReconcile = true
            if state == .listening && !hasActiveLiveVoiceUtterance {
                pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
                await applyPendingVoiceLocaleSwitchIfIdleListening()
                return
            } else {
                pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
            }
        }
        await syncCaptureSamplingMode()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return }
        publishProjection()
    }

    public func setActionSpeedProfile(
        _ profile: ActionSpeedProfile,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        actionSpeedProfile = profile
        publishProjection()
    }

    public func stopSession() async {
        _ = await performExplicitStop(branch: .ownSurfaceHUDStop)
    }

    public func handleAbortEvent(_ event: AbortEvent) async {
        if ignoredInternalAbortEpochs.contains(event.newEpoch) {
            if event.newEpoch > lastHandledAbortEpoch {
                receivedIgnoredLegacyInternalEpochs.insert(event.newEpoch)
            }
            advancePastContiguousReceivedIgnoredLegacyEpochs()
            return
        }
        let nextState = event.resultingSessionState
        if nextState == .stopped {
            guard event.newEpoch > lastHandledHardStopAbortEpoch else {
                return
            }
            // R12-B2: Real AbortController hard cutoffs already advanced latestHardStopAbortEpoch()
            // at cutoff time. Only bump explicitStopGeneration for synthetic direct-injected test events
            // (or legacy doubles) whose epoch exceeds latestHardStopAbortEpoch().
            if event.newEpoch > abortController.latestHardStopAbortEpoch() {
                bumpExplicitStopGeneration()
            }
            lastHandledHardStopAbortEpoch = max(lastHandledHardStopAbortEpoch, event.newEpoch)
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, event.newEpoch)
        } else {
            guard event.newEpoch > lastHandledAbortEpoch else {
                return
            }
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, event.newEpoch)
        }
        let hardStopHandlerID: UUID?
        if nextState == .stopped {
            let id = UUID()
            inFlightHardStopAbortEpochs[id] = event.newEpoch
            hardStopHandlerID = id
        } else {
            hardStopHandlerID = nil
        }
        defer {
            if let hardStopHandlerID {
                inFlightHardStopAbortEpochs.removeValue(forKey: hardStopHandlerID)
                lastCompletedHardStopAbortEpoch = max(lastCompletedHardStopAbortEpoch, event.newEpoch)
            }
        }
        let detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
        advancePastContiguousReceivedIgnoredLegacyEpochs()
        lastObservedAbortEvent = event
        turnGeneration &+= 1
        abortController.setActingState(false)

        state = nextState
        if nextState == .stopped {
            pendingResumeUtterance = nil
            requiresFreshObservationOnResume = false
            desiredModalityAfterPermissionGrant = nil
        } else if nextState == .paused(.modelChanged) {
            requiresFreshObservationOnResume = true
        }
        let outgoingBackend = backend
        let hadComposerHold = composerTypingState.holdsMotor
        composerTypingState = .inactive
        resumeAllComposerHoldWaiters()
        discardAllUnfinalizedAssistantPreviews()
        retireCurrentSpeechSession()
        spawnBackendCancellation(for: outgoingBackend)

        if hadComposerHold {
            await motorExecutor.setComposerMotorHold(false)
        }
        await clearSpeculativePreviewIfNeeded()

        await completeVoiceSessionTeardown(detachedVoiceSession)
        await stopAllTTSImmediately()

        await syncCaptureSamplingMode()
        publishProjection()
    }

    public func handleQuotaOrRateLimited(retryAfterSeconds: TimeInterval? = nil) async {
        let myStopBarrier = currentStopBarrier()
        let myActivationGen = advanceVoiceActivationGeneration(invalidatingSelf: true)
        voiceListeningIntentActive = false
        activeSpeechInputSessionID = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        activeVoiceSessionStopBarrier = nil
        pendingVoiceLocaleSwitchOnListening = nil
        if state == .thinking || state == .acting {
            silentBumpAbortEpoch()
            abortController.setActingState(false)
        }
        if let clamped = ProviderError.clampedRetryAfterSeconds(retryAfterSeconds) {
            lastQuotaOrLimitNotice = "Rate or plan quota limit reached (retry after \(clamped)s)."
        } else {
            lastQuotaOrLimitNotice = "Rate or plan quota limit reached."
        }
        state = .paused(.quotaOrRateLimited)
        turnGeneration &+= 1
        let outgoingBackend = backend
        let hadComposerHold = composerTypingState.holdsMotor
        composerTypingState = .inactive
        resumeAllComposerHoldWaiters()
        discardAllUnfinalizedAssistantPreviews()
        retireCurrentSpeechSession()
        spawnBackendCancellation(for: outgoingBackend)

        if hadComposerHold {
            await motorExecutor.setComposerMotorHold(false)
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else {
                if let speechInput {
                    await speechInput.stopListening(cancellingSessionIDsUpTo: myActivationGen)
                    if let current = lastUnstoppedSpeechInputSessionID, current <= myActivationGen {
                        lastUnstoppedSpeechInputSessionID = nil
                    }
                }
                return
            }
        }
        await clearSpeculativePreviewIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else {
            if let speechInput {
                await speechInput.stopListening(cancellingSessionIDsUpTo: myActivationGen)
                if let current = lastUnstoppedSpeechInputSessionID, current <= myActivationGen {
                    lastUnstoppedSpeechInputSessionID = nil
                }
            }
            return
        }

        // Quota exhaustion halts both task execution and microphone listening + local TTS.
        if let speechInput {
            await speechInput.stopListening(cancellingSessionIDsUpTo: myActivationGen)
            if let current = lastUnstoppedSpeechInputSessionID, current <= myActivationGen {
                lastUnstoppedSpeechInputSessionID = nil
            }
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
        }
        await audioController.stopListening()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
        await stopAllTTSImmediately()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }

        await syncCaptureSamplingMode()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myActivationGen else { return }
        publishProjection()
    }

    public func resumeSession(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        if let prepared = await resumeSessionReturningPreparedTurn(expectedStopBarrier: expectedStopBarrier) {
            await runPreparedTurn(prepared)
        }
    }

    internal func resumeSessionReturningPreparedTurn(
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async -> PreparedCoordinatorTurn? {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return nil
        }
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) else { return nil }

        guard case .paused(let reason) = state else {
            return nil
        }
        let entryTurnGeneration = turnGeneration
        let entryStateTransitionGeneration = stateTransitionGeneration
        let entryModelSwitchSequence = modelSwitchSequence
        let entryModelConfigRevision = modelConfigRevision
        let entryReadinessRefreshGeneration = readinessRefreshGeneration
        var expectedActiveOllamaLocalityRevision = activeOllamaLocalityRevision
        var clearedPausedReasonExplicitly = false
        var shouldClearFreshObservationFlag = false
        var pendingFreshObservationSnapshot: ObservationSnapshot? = nil
        var expectedStateTransitionGenAfterSwitch = entryStateTransitionGeneration
        let entryPauseStillCurrent: (UInt64, Bool) -> Bool = { expectedLocalityRevision, requireNoUnacknowledgedBackendExternal in
            let modelChangedReadinessOK: Bool
            if reason == .modelChanged {
                modelChangedReadinessOK = (self.readinessRefreshGeneration == entryReadinessRefreshGeneration)
                    && (self.activeOllamaLocalityRevision == expectedLocalityRevision)
                    && (!requireNoUnacknowledgedBackendExternal
                        || self.activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil)
            } else {
                modelChangedReadinessOK = true
            }
            return self.isStopBarrierCurrent(myStopBarrier)
                && self.turnGeneration == entryTurnGeneration
                && self.state == .paused(reason)
                && self.stateTransitionGeneration == entryStateTransitionGeneration
                && self.modelSwitchSequence == entryModelSwitchSequence
                && self.modelConfigRevision == entryModelConfigRevision
                && modelChangedReadinessOK
        }

        switch reason {
        case .permissionRevoked(let revokedKind):
            refreshCachedPermissions()
            switch revokedKind {
            case .microphone:
                guard permissionMonitor.preflightVoiceListening().isGranted else {
                    publishProjection()
                    return nil
                }
                if shouldFailClosedForUnloadedPersistedConfiguration(selection: savedModelSelection) {
                    pendingVoiceLocaleSwitchOnListening = nil
                    state = .paused(.modelChanged)
                    requiresFreshObservationOnResume = true
                    let writtenStateGen = stateTransitionGeneration
                    await syncCaptureSamplingMode()
                    guard isStopBarrierCurrent(myStopBarrier),
                          turnGeneration == entryTurnGeneration,
                          stateTransitionGeneration == writtenStateGen else {
                        return nil
                    }
                    publishProjection()
                    return nil
                }
                if desiredModalityAfterPermissionGrant == .voice || inputModality == .voice {
                    desiredModalityAfterPermissionGrant = nil
                    let activated = await activateVoiceModality(
                        isUserInitiated: false,
                        expectedStopBarrier: myStopBarrier,
                        requiredPausedReasonToClear: .permissionRevoked(.microphone)
                    )
                    guard activated,
                          isStopBarrierCurrent(myStopBarrier),
                          turnGeneration == entryTurnGeneration,
                          (state == .listening || state == .muted) else {
                        return nil
                    }
                    clearedPausedReasonExplicitly = true
                    expectedStateTransitionGenAfterSwitch = stateTransitionGeneration
                }
            case .screenRecording:
                guard permissionMonitor.isGranted(.screenRecording) else {
                    publishProjection()
                    return nil
                }
            case .accessibility:
                guard permissionMonitor.preflightCapture().isGranted else {
                    publishProjection()
                    return nil
                }
            case .inputMonitoring:
                guard permissionMonitor.isGranted(.inputMonitoring) else {
                    publishProjection()
                    return nil
                }
            }

        case .quotaOrRateLimited:
            if shouldFailClosedForUnloadedPersistedConfiguration(selection: savedModelSelection) {
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.modelChanged)
                requiresFreshObservationOnResume = true
                let writtenStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier),
                      turnGeneration == entryTurnGeneration,
                      stateTransitionGeneration == writtenStateGen else {
                    return nil
                }
                publishProjection()
                return nil
            }
            guard await ensureLiveVoiceSessionForResume(
                expectedStopBarrier: myStopBarrier,
                forceUnmute: true,
                expectedTurnGeneration: entryTurnGeneration,
                expectedStateTransitionGeneration: entryStateTransitionGeneration,
                requiredPausedReasonToClear: .quotaOrRateLimited,
                expectedModelSwitchSequence: entryModelSwitchSequence,
                expectedModelConfigRevision: entryModelConfigRevision
            ) else {
                return nil
            }
            guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, true) else { return nil }

        case .visionUnsupported, .authRequired, .speechAssetMissing:
            return nil

        case .modelUnavailable:
            return await recheckBackendReadinessReturningPreparedTurn(expectedStopBarrier: myStopBarrier)

        case .modelChanged:
            if shouldFailClosedForUnloadedPersistedConfiguration(selection: savedModelSelection) {
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.modelChanged)
                requiresFreshObservationOnResume = true
                let writtenStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier),
                      turnGeneration == entryTurnGeneration,
                      stateTransitionGeneration == writtenStateGen else {
                    return nil
                }
                publishProjection()
                return nil
            }
            let evalBackend = backend
            let evalSelection = savedModelSelection
            let evalEndpoints = endpointConfigurations
            let evalRoute: OllamaRouteDescriptor? = {
                guard case .configuredEndpoint(let id) = evalSelection,
                      let ep = evalEndpoints.first(where: { $0.id == id }),
                      ep.preset == .ollama else {
                    return nil
                }
                return OllamaRouteDescriptor(endpoint: ep)
            }()
            let evalVertexID = vertexEndpointIDIfVertex(selection: evalSelection, in: evalEndpoints)
            let evalVertexProbe = evalVertexID.map { registerVertexProbeAbortToken(for: $0) }
            defer {
                if let evalVertexID, let evalVertexProbe {
                    unregisterVertexProbeAbortToken(for: evalVertexID, runID: evalVertexProbe.runID)
                }
            }
            let (effectiveReadiness, activeGate) = await readinessController.evaluateBackendReadiness(
                backend: evalBackend,
                selection: evalSelection,
                endpoints: evalEndpoints,
                ollamaLocalityStatuses: ollamaLocalityStatuses,
                ollamaLocalityObservationSequences: latestAdoptedOllamaLocalitySequenceByEndpointID,
                probeAbortToken: evalVertexProbe?.token ?? .never
            )
            guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, false) else { return nil }
            if let activeGate,
               activeGate.isFreshLocalityObservation,
               let obsSeq = activeGate.localityObservationSequence {
                let mergeResult = mergeSingleOllamaLocality(
                    activeGate.localityStatus,
                    for: activeGate.endpointID,
                    observationSequence: obsSeq
                )
                if mergeResult.didChange || mergeResult.sequenceAdvanced {
                    if mergeResult.didChange {
                        expectedActiveOllamaLocalityRevision = activeOllamaLocalityRevision
                    }
                    await syncActiveBackendOllamaLocalityIfNeeded()
                    guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, false) else { return nil }
                }
                if !mergeResult.accepted,
                   !activeGate.isRouteMismatch,
                   activeUnacknowledgedExternalOllamaLocality() == nil,
                   case .requiresExternalRouteAcknowledgement = effectiveReadiness {
                    return nil
                }
            }
            let isSameBackendAndRouteForResume: Bool = {
                guard !Self.backendsDiffer(evalBackend, backend),
                      savedModelSelection == evalSelection else {
                    return false
                }
                guard let evalRoute else {
                    return true
                }
                guard case .configuredEndpoint(let id) = savedModelSelection,
                      let currentEp = endpointConfigurations.first(where: { $0.id == id }),
                      currentEp.preset == .ollama else {
                    return false
                }
                return OllamaRouteDescriptor(endpoint: currentEp) == evalRoute
            }()
            let backendIndependentReportChanged = updateActiveBackendIndependentExternalOllamaReport(
                from: activeGate,
                endpoints: endpointConfigurations,
                isSameBackendAndRoute: isSameBackendAndRouteForResume
            )

            switch effectiveReadinessWithLiveExternalOllamaGate(
                effectiveReadiness,
                underlyingDiagnostic: activeGate?.underlyingBackendReadiness,
                isStructuralRouteMismatch: activeGate?.isRouteMismatch == true || activeGate == nil
            ) {
            case .ready:
                if backendIndependentReportChanged {
                    rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
                    provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                        rawProvenanceBadge,
                        selection: savedModelSelection,
                        endpoints: endpointConfigurations,
                        imageAttached: false
                    )
                }
                break
            case .unavailable(let unavailableReason):
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.modelUnavailable(unavailableReason))
                let writtenStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier),
                      turnGeneration == entryTurnGeneration,
                      stateTransitionGeneration == writtenStateGen else {
                    return nil
                }
                publishProjection()
                return nil
            case .authRequired:
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.authRequired)
                let writtenStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier),
                      turnGeneration == entryTurnGeneration,
                      stateTransitionGeneration == writtenStateGen else {
                    return nil
                }
                publishProjection()
                return nil
            case .quotaOrRateLimited:
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.quotaOrRateLimited)
                let writtenStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier),
                      turnGeneration == entryTurnGeneration,
                      stateTransitionGeneration == writtenStateGen else {
                    return nil
                }
                publishProjection()
                return nil
            case .networkError:
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.networkError)
                let writtenStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier),
                      turnGeneration == entryTurnGeneration,
                      stateTransitionGeneration == writtenStateGen else {
                    return nil
                }
                publishProjection()
                return nil
            case .requiresExternalRouteAcknowledgement(let locality):
                let rawBadge = await backend.provenance(
                    activeCustomRuleCount: activeCustomRules.count,
                    imageAttached: false
                )
                guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, false) else { return nil }
                if case .configuredEndpoint(let endpointID) = savedModelSelection,
                   let activeGate,
                   activeGate.isFreshLocalityObservation,
                   let obsSeq = activeGate.localityObservationSequence {
                    let mergeResult = mergeSingleOllamaLocality(
                        locality,
                        for: endpointID,
                        observationSequence: obsSeq
                    )
                    if mergeResult.didChange || mergeResult.sequenceAdvanced {
                        if mergeResult.didChange {
                            expectedActiveOllamaLocalityRevision = activeOllamaLocalityRevision
                        }
                        await syncActiveBackendOllamaLocalityIfNeeded()
                        guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, false) else { return nil }
                    }
                    if !mergeResult.accepted,
                       !activeGate.isRouteMismatch,
                       activeUnacknowledgedExternalOllamaLocality() == nil {
                        return nil
                    }
                }
                if isExternalOllamaGateSupersededByNewerLocalOrAcknowledgement(activeGate) {
                    return nil
                }
                let syncedRawBadge = syncingBadgeWithLiveCustomInstructionCount(rawBadge)
                rawProvenanceBadge = syncedRawBadge
                let enrichedBadge = enrichProvenanceBadgeWithMergedLocality(
                    syncedRawBadge,
                    selection: savedModelSelection,
                    endpoints: endpointConfigurations,
                    imageAttached: false
                )
                provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: locality)
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.modelChanged)
                let writtenStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier),
                      turnGeneration == entryTurnGeneration,
                      stateTransitionGeneration == writtenStateGen else {
                    return nil
                }
                publishProjection()
                return nil
            }

        case .manualTakeover, .protectedAppBlocked, .networkError, .targetAmbiguousOrStalled:
            break
        }

        if !clearedPausedReasonExplicitly {
            guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, true) else { return nil }
        }
        if shouldFailClosedForUnloadedPersistedConfiguration(selection: savedModelSelection) {
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        }
        // When no turn utterance is pending, capture a fresh ObservationSnapshot directly on [ Resume ]
        // (when capture TCC is granted) before returning to resting state; when an utterance IS pending,
        // `executeTurnPipeline` captures the fresh ObservationSnapshot as its first perception step.
        if pendingResumeUtterance == nil && requiresFreshObservationOnResume {
            if permissionMonitor.preflightCapture(requiresScreenRecording: false).isGranted {
                snapshotEpochCounter &+= 1
                let freshEpoch = snapshotEpochCounter
                let freshSnapshot = await perception.captureSnapshot(epoch: freshEpoch)
                if clearedPausedReasonExplicitly {
                    guard isStopBarrierCurrent(myStopBarrier),
                          turnGeneration == entryTurnGeneration,
                          stateTransitionGeneration == expectedStateTransitionGenAfterSwitch,
                          modelSwitchSequence == entryModelSwitchSequence,
                          modelConfigRevision == entryModelConfigRevision,
                          (state == .listening || state == .muted) else {
                        return nil
                    }
                } else {
                    guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, true),
                          activeUnacknowledgedExternalOllamaLocality() == nil,
                          activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil else {
                        return nil
                    }
                }
                pendingFreshObservationSnapshot = freshSnapshot
                shouldClearFreshObservationFlag = true
            }
        }
        guard await ensureLiveVoiceSessionForResume(
            expectedStopBarrier: myStopBarrier,
            expectedTurnGeneration: entryTurnGeneration,
            expectedStateTransitionGeneration: expectedStateTransitionGenAfterSwitch,
            requiredPausedReasonToClear: clearedPausedReasonExplicitly ? nil : reason,
            expectedModelSwitchSequence: entryModelSwitchSequence,
            expectedModelConfigRevision: entryModelConfigRevision,
            expectedReadinessRefreshGeneration: (reason == .modelChanged) ? entryReadinessRefreshGeneration : nil,
            expectedActiveOllamaLocalityRevision: (reason == .modelChanged) ? expectedActiveOllamaLocalityRevision : nil
        ) else {
            return nil
        }
        if clearedPausedReasonExplicitly {
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == expectedStateTransitionGenAfterSwitch,
                  modelSwitchSequence == entryModelSwitchSequence,
                  modelConfigRevision == entryModelConfigRevision,
                  (state == .listening || state == .muted) else {
                return nil
            }
        } else {
            guard entryPauseStillCurrent(expectedActiveOllamaLocalityRevision, true),
                  activeUnacknowledgedExternalOllamaLocality() == nil,
                  activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil else {
                return nil
            }
        }
        if let freshSnapshot = pendingFreshObservationSnapshot {
            latestObservationSnapshot = freshSnapshot
        }
        if shouldClearFreshObservationFlag {
            requiresFreshObservationOnResume = false
        }
        return await resumePendingUtteranceOrEnterRestingStateReturningPreparedTurn(expectedStopBarrier: myStopBarrier)
    }

    private func ensureLiveVoiceSessionForResume(
        expectedStopBarrier myStopBarrier: StopBarrierSnapshot,
        forceUnmute: Bool = false,
        expectedTurnGeneration: UInt64? = nil,
        expectedStateTransitionGeneration: UInt64? = nil,
        requiredPausedReasonToClear: PauseReason? = nil,
        expectedModelSwitchSequence: UInt64? = nil,
        expectedModelConfigRevision: UInt64? = nil,
        expectedReadinessRefreshGeneration: UInt64? = nil,
        expectedActiveOllamaLocalityRevision: UInt64? = nil
    ) async -> Bool {
        let stateGuard = VoiceActivationStateGuard(
            entryState: state,
            entryTurnGeneration: expectedTurnGeneration ?? turnGeneration,
            entryStateTransitionGeneration: expectedStateTransitionGeneration ?? stateTransitionGeneration,
            requiredPausedReasonToClear: requiredPausedReasonToClear,
            expectedModelSwitchSequence: expectedModelSwitchSequence,
            expectedModelConfigRevision: expectedModelConfigRevision,
            expectedReadinessRefreshGeneration: expectedReadinessRefreshGeneration,
            expectedActiveOllamaLocalityRevision: expectedActiveOllamaLocalityRevision
        )
        let turnStillMatches = {
            expectedTurnGeneration.map { self.turnGeneration == $0 } ?? true
        }
        guard turnStillMatches(), canStillTransitionVoiceActivationState(stateGuard) else {
            return false
        }
        guard inputModality == .voice, (forceUnmute || !isMicMuted) else {
            return true
        }
        let sessionLocaleReadyForReuse: Bool
        if activeSpeechInputSessionRequiresLocaleReconcile {
            if let activeLocale = activeSpeechInputSessionLocale,
               let audioLocale = activeAudioControllerLocale {
                sessionLocaleReadyForReuse =
                    SpeechReadinessProbe.canonicalLocaleIdentifier(activeLocale)
                    == SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale)
                    && SpeechReadinessProbe.canonicalLocaleIdentifier(audioLocale)
                    == SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale)
                    && SpeechReadinessProbe.containsLocale(selectedSpeechLocale, in: installedSpeechLocales)
            } else {
                sessionLocaleReadyForReuse = false
            }
        } else {
            sessionLocaleReadyForReuse = true
        }
        if !forceUnmute,
           turnStillMatches(),
           canStillTransitionVoiceActivationState(stateGuard),
           voiceListeningIntentActive,
           activeSpeechInputSessionID != nil,
           activeSpeechInputSessionReady,
           pendingVoiceActivationContext == nil,
           sessionLocaleReadyForReuse,
           let existingBarrier = activeVoiceSessionStopBarrier,
           isStopBarrierCurrent(existingBarrier) {
            return true
        }

        let myActivationGen = advanceVoiceActivationGeneration(invalidatingSelf: false)
        voiceListeningIntentActive = true
        activeSpeechInputSessionID = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        activeVoiceSessionStopBarrier = nil

        let micCheck = permissionMonitor.preflightVoiceListening()
        refreshCachedPermissions()
        if case .denied(let perm) = micCheck {
            let canWritePauseState = canStillTransitionVoiceActivationState(stateGuard, forFailure: true)
            voiceListeningIntentActive = false
            activeSpeechInputSessionID = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = nil
            pendingVoiceLocaleSwitchOnListening = nil
            if canWritePauseState {
                state = .paused(.permissionRevoked(perm))
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            await syncCaptureSamplingMode()
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            if canWritePauseState {
                publishProjection()
            }
            return false
        }

        let activeSpeechAssets = effectiveSpeechAssets
        let supported = await activeSpeechAssets.supportedLocales()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
        guard turnStillMatches(), canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return false
        }
        supportedSpeechLocales = supported

        let installed = await activeSpeechAssets.installedLocales()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
        guard turnStillMatches(), canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return false
        }
        installedSpeechLocales = installed

        guard SpeechReadinessProbe.containsLocale(selectedSpeechLocale, in: installedSpeechLocales) else {
            let missingLocale = selectedSpeechLocale
            let canWriteMissingPause = canStillTransitionVoiceActivationState(stateGuard, forFailure: true)
            voiceListeningIntentActive = false
            activeSpeechInputSessionID = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = nil
            pendingVoiceLocaleSwitchOnListening = nil
            if canWriteMissingPause {
                state = .paused(.speechAssetMissing(localeIdentifier: missingLocale))
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            await syncCaptureSamplingMode()
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            if canWriteMissingPause {
                publishProjection()
            }
            return false
        }

        let startedLocale = selectedSpeechLocale
        pendingVoiceActivationContext = (
            generation: myActivationGen,
            stopBarrier: myStopBarrier,
            stateGuard: stateGuard,
            targetLocale: SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale)
        )
        defer {
            if pendingVoiceActivationContext?.generation == myActivationGen {
                pendingVoiceActivationContext = nil
            }
        }

        guard await startSpeechInputListeningFailClosed(
            localeIdentifier: startedLocale,
            expectedActivationGeneration: myActivationGen,
            expectedStopBarrier: myStopBarrier,
            stateGuard: stateGuard
        ) else {
            return false
        }
        guard activeSpeechInputSessionID == myActivationGen,
              activeSpeechInputSessionReady,
              voiceActivationGeneration == myActivationGen,
              voiceListeningIntentActive,
              isStopBarrierCurrent(myStopBarrier) else {
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            return false
        }
        guard turnStillMatches(), canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return false
        }
        await audioController.setMicrophoneMuted(false)
        guard activeSpeechInputSessionID == myActivationGen,
              activeSpeechInputSessionReady,
              voiceActivationGeneration == myActivationGen,
              voiceListeningIntentActive,
              isStopBarrierCurrent(myStopBarrier) else {
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            return false
        }
        guard turnStillMatches(), canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return false
        }
        await audioController.startListening(localeIdentifier: startedLocale)
        guard activeSpeechInputSessionID == myActivationGen,
              activeSpeechInputSessionReady,
              voiceActivationGeneration == myActivationGen,
              voiceListeningIntentActive,
              isStopBarrierCurrent(myStopBarrier) else {
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            return false
        }
        guard turnStillMatches(), canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return false
        }
        activeAudioControllerLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale)
        if forceUnmute {
            isMicMuted = false
        }
        if pendingVoiceActivationContext?.generation == myActivationGen {
            pendingVoiceActivationContext = nil
        }
        if SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale)
            != SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale) {
            pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
            activeSpeechInputSessionRequiresLocaleReconcile = true
        }
        return true
    }

    public func resumeTaskOnlyMuted(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        if let prepared = await resumeTaskOnlyMutedReturningPreparedTurn(expectedStopBarrier: expectedStopBarrier) {
            await runPreparedTurn(prepared)
        }
    }

    internal func resumeTaskOnlyMutedReturningPreparedTurn(
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async -> PreparedCoordinatorTurn? {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return nil
        }
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) else { return nil }

        guard state == .paused(.quotaOrRateLimited) else {
            return nil
        }
        let entryTurnGeneration = turnGeneration
        let entryStateTransitionGeneration = stateTransitionGeneration
        if shouldFailClosedForUnloadedPersistedConfiguration(selection: savedModelSelection) {
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        }

        let myVoiceGen = advanceVoiceActivationGeneration(invalidatingSelf: true)
        voiceListeningIntentActive = false
        activeSpeechInputSessionID = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        activeVoiceSessionStopBarrier = nil

        // Keep microphone strictly muted and never re-enter `.listening`.
        isMicMuted = true
        retireCurrentSpeechSession()
        await clearSpeculativePreviewIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return nil }
        if let speechInput {
            await speechInput.setMicrophoneMuted(true)
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return nil }
            await speechInput.stopListening(cancellingSessionIDsUpTo: myVoiceGen)
            if voiceActivationGeneration == myVoiceGen {
                lastUnstoppedSpeechInputSessionID = nil
            }
            guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return nil }
        }
        await audioController.setMicrophoneMuted(true)
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return nil }
        await audioController.stopListening()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return nil }
        await stopAllTTSImmediately()
        guard isStopBarrierCurrent(myStopBarrier) && voiceActivationGeneration == myVoiceGen else { return nil }
        guard turnGeneration == entryTurnGeneration,
              state == .paused(.quotaOrRateLimited),
              stateTransitionGeneration == entryStateTransitionGeneration else {
            return nil
        }
        if shouldFailClosedForUnloadedPersistedConfiguration(selection: savedModelSelection) {
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        }

        if let utterance = pendingResumeUtterance {
            turnGeneration &+= 1
            let generation = turnGeneration
            let turnID = UUID()
            publishProjection()
            return PreparedCoordinatorTurn(
                userUtterance: utterance,
                turnID: turnID,
                generation: generation,
                expectedStopBarrier: myStopBarrier
            )
        }

        state = (inputModality == .voice) ? .muted : .idle
        let writtenStateGen = stateTransitionGeneration
        await syncCaptureSamplingMode()
        guard isStopBarrierCurrent(myStopBarrier),
              voiceActivationGeneration == myVoiceGen,
              stateTransitionGeneration == writtenStateGen else {
            return nil
        }
        publishProjection()
        return nil
    }

    public func clearAnnotations(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        let myBridgeSeq = overlayBridgeSequence
        overlayPresentationGeneration &+= 1
        let myOverlayGen = overlayPresentationGeneration
        previewPresentationGeneration &+= 1
        let myPreviewGen = previewPresentationGeneration
        lastCommittedAnnotationPayload = nil
        if let overlayBridge {
            await overlayBridge.clearAll()
        }
        if overlayBridgeSequence == myBridgeSeq && overlayPresentationGeneration == myOverlayGen {
            activeAnnotations.removeAll()
            hasActiveOverlays = false
        }
        if overlayBridgeSequence == myBridgeSeq && previewPresentationGeneration == myPreviewGen {
            activeSpeculativePreviewRing = nil
            speculativeEngine.recordRenderedPreviewRing(nil)
        }
        publishProjection()
    }

    public func dismissAnnotation(
        id: String,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        overlayPresentationGeneration &+= 1
        let myOverlayGen = overlayPresentationGeneration
        let bridgeRemaining: [ResolvedAnnotationItem]?
        if let overlayBridge {
            bridgeRemaining = await overlayBridge.dismissAnnotation(id: trimmed)
        } else {
            bridgeRemaining = nil
        }
        guard overlayPresentationGeneration == myOverlayGen else {
            return
        }
        if let bridgeRemaining {
            activeAnnotations = bridgeRemaining
        } else {
            activeAnnotations.removeAll { $0.id == trimmed }
        }
        if var prior = lastCommittedAnnotationPayload {
            prior.specs.removeAll { $0.id == trimmed }
            lastCommittedAnnotationPayload = prior.specs.isEmpty ? nil : prior
        }
        hasActiveOverlays = !activeAnnotations.isEmpty
        publishProjection()
    }

    fileprivate func handleExternalOverlayDismissal(
        id: String,
        remainingAnnotations: [ResolvedAnnotationItem],
        sourceBridgeSequence: UInt64
    ) {
        guard sourceBridgeSequence == overlayBridgeSequence else {
            return
        }
        overlayPresentationGeneration &+= 1
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainingAnnotations.isEmpty || activeAnnotations.contains(where: { $0.id == trimmed }) {
            activeAnnotations = remainingAnnotations
        } else {
            activeAnnotations.removeAll { $0.id == trimmed }
        }
        if var prior = lastCommittedAnnotationPayload {
            let remainingIDs = Set(activeAnnotations.map(\.id))
            prior.specs.removeAll { !remainingIDs.contains($0.id) }
            lastCommittedAnnotationPayload = prior.specs.isEmpty ? nil : prior
        }
        hasActiveOverlays = !activeAnnotations.isEmpty
        publishProjection()
    }

    internal func handleOpenPrivacySettingsInlineControl(
        fallbackPermission: PermissionKind?,
        expectedStopBarrier: StopBarrierSnapshot?
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        if case .paused(.permissionRevoked) = state {
            await handleInlineControl(.openPrivacySettings, expectedStopBarrier: myStopBarrier)
        } else if let fallbackPermission {
            openPrivacyOrSystemSettings(for: .permission(fallbackPermission), expectedStopBarrier: myStopBarrier)
        } else {
            await handleInlineControl(.openPrivacySettings, expectedStopBarrier: myStopBarrier)
        }
    }

    internal func handleInstallSpeechPackInlineControl(
        fallbackLocale: String?,
        expectedStopBarrier: StopBarrierSnapshot?
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        if case .paused(.speechAssetMissing) = state {
            await handleInlineControl(.installSpeechPack, expectedStopBarrier: myStopBarrier)
        } else if let fallbackLocale {
            await requestSpeechPackInstall(locale: fallbackLocale, expectedStopBarrier: myStopBarrier)
        } else {
            await handleInlineControl(.installSpeechPack, expectedStopBarrier: myStopBarrier)
        }
    }

    public func handleInlineControl(
        _ control: InlineControlID,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        if let prepared = await handleInlineControlReturningPreparedTurn(
            control,
            expectedStopBarrier: expectedStopBarrier
        ) {
            await runPreparedTurn(prepared)
        }
    }

    internal func handleInlineControlReturningPreparedTurn(
        _ control: InlineControlID,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async -> PreparedCoordinatorTurn? {
        switch control {
        case .stopPink, .stopInline:
            await stopSession()
            return nil
        case .cancelReview:
            _ = await performExplicitStop(branch: .reviewCancel)
            return nil
        default:
            break
        }
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return nil
        }
        switch control {
        case .composer:
            break
        case .modalityToggle(let target):
            if inputModality != target {
                await toggleInputModality(expectedStopBarrier: myStopBarrier)
            }
        case .switchToTextCmdD:
            await switchToTextModality(expectedStopBarrier: myStopBarrier)
        case .muteMic:
            await setMicMuted(true, expectedStopBarrier: myStopBarrier)
        case .unmuteMic:
            await setMicMuted(false, expectedStopBarrier: myStopBarrier)
        case .modelSelector, .selectModel, .signInOrUpdateKey:
            break
        case .stopPink, .stopInline, .cancelReview:
            break
        case .approveOnce:
            break
        case .resume:
            return await resumeSessionReturningPreparedTurn(expectedStopBarrier: myStopBarrier)
        case .resumeTaskOnlyMuted:
            return await resumeTaskOnlyMutedReturningPreparedTurn(expectedStopBarrier: myStopBarrier)
        case .recheckReadiness:
            return await recheckBackendReadinessReturningPreparedTurn(expectedStopBarrier: myStopBarrier)
        case .openSystemSettings:
            openPrivacyOrSystemSettings(for: .appleIntelligence, expectedStopBarrier: myStopBarrier)
        case .openPrivacySettings:
            if case .paused(.permissionRevoked(let perm)) = state {
                openPrivacyOrSystemSettings(for: .permission(perm), expectedStopBarrier: myStopBarrier)
            } else {
                openPrivacyOrSystemSettings(for: .permission(.accessibility), expectedStopBarrier: myStopBarrier)
            }
        case .installSpeechPack:
            if case .paused(.speechAssetMissing(let missingLocale)) = state {
                await requestSpeechPackInstall(locale: missingLocale, expectedStopBarrier: myStopBarrier)
            } else {
                await requestSpeechPackInstall(locale: selectedSpeechLocale, expectedStopBarrier: myStopBarrier)
            }
        }
        return nil
    }

    // MARK: - T4 Scripted Open-Loop 6-Step 210 ms Plan Entry Point

    public func runT4ScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint] = ScriptedOpenLoopPlanResult.defaultT4TargetsQuartzPt,
        candidates: [CandidateElement?]? = nil,
        snapshotEpoch: UInt64? = nil,
        onStepEmitted: (@Sendable (MotorDispatchRecord) -> Void)? = nil
    ) async -> ScriptedOpenLoopPlanResult {
        let sixTargets: [CGPoint]
        if targetsQuartzPt.count == ScriptedOpenLoopPlanResult.t4StepCount {
            sixTargets = targetsQuartzPt
        } else if targetsQuartzPt.count > ScriptedOpenLoopPlanResult.t4StepCount {
            sixTargets = Array(targetsQuartzPt.prefix(ScriptedOpenLoopPlanResult.t4StepCount))
        } else {
            var padded = targetsQuartzPt
            while padded.count < ScriptedOpenLoopPlanResult.t4StepCount {
                let fallbackIndex = padded.count % ScriptedOpenLoopPlanResult.defaultT4TargetsQuartzPt.count
                padded.append(ScriptedOpenLoopPlanResult.defaultT4TargetsQuartzPt[fallbackIndex])
            }
            sixTargets = padded
        }

        return await runScriptedOpenLoopPlan(
            targetsQuartzPt: sixTargets,
            candidates: candidates,
            snapshotEpoch: snapshotEpoch,
            speedProfile: .balanced,
            onStepEmitted: onStepEmitted
        )
    }

    public func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?]? = nil,
        snapshotEpoch: UInt64? = nil,
        speedProfile: ActionSpeedProfile = .balanced,
        onStepEmitted: (@Sendable (MotorDispatchRecord) -> Void)? = nil
    ) async -> ScriptedOpenLoopPlanResult {
        let actionPerm = permissionMonitor.preflightAction()
        refreshCachedPermissions()
        if case .denied(let deniedPerm) = actionPerm {
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.permissionRevoked(deniedPerm))
            await syncCaptureSamplingMode()
            publishProjection()
            return ScriptedOpenLoopPlanResult(
                speedProfile: speedProfile,
                emittedRecords: [],
                finalSessionState: state,
                abortEvent: nil
            )
        }

        let myStopBarrier = currentStopBarrier()
        turnGeneration &+= 1
        let generation = turnGeneration
        lastObservedAbortEvent = nil

        let resolvedEpoch: UInt64
        if let snapshotEpoch {
            resolvedEpoch = snapshotEpoch
        } else {
            snapshotEpochCounter &+= 1
            resolvedEpoch = snapshotEpochCounter
        }

        let resolvedCandidates: [CandidateElement?]
        if let candidates, candidates.count == targetsQuartzPt.count {
            resolvedCandidates = candidates
        } else if let candidates {
            var normalized = Array(candidates.prefix(targetsQuartzPt.count))
            while normalized.count < targetsQuartzPt.count {
                normalized.append(nil)
            }
            resolvedCandidates = normalized
        } else {
            resolvedCandidates = Array(repeating: nil, count: targetsQuartzPt.count)
        }

        state = .acting
        await syncCaptureSamplingMode()
        abortController.setActingState(true)
        let abortToken = abortController.issueToken(isSessionActing: true)
        publishProjection()

        let emitted = await motorExecutor.runScriptedOpenLoopPlan(
            targetsQuartzPt: targetsQuartzPt,
            candidates: resolvedCandidates,
            snapshotEpoch: resolvedEpoch,
            speedProfile: speedProfile,
            abortToken: abortToken,
            onStepEmitted: { record in
                onStepEmitted?(record)
            }
        )

        if turnGeneration == generation {
            abortController.setActingState(false)
        }

        if abortToken.isAborted {
            await drainPendingAbortEventsIfNeeded(targetEpoch: abortToken.currentGlobalEpoch)
        }

        if !abortToken.isAborted && turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) {
            await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
            guard !abortToken.isAborted && turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else {
                await syncCaptureSamplingMode()
                return ScriptedOpenLoopPlanResult(
                    speedProfile: speedProfile,
                    emittedRecords: emitted,
                    finalSessionState: state,
                    abortEvent: lastObservedAbortEvent
                )
            }
            await syncCaptureSamplingMode()
            guard !abortToken.isAborted && turnGeneration == generation && isStopBarrierCurrent(myStopBarrier) else {
                return ScriptedOpenLoopPlanResult(
                    speedProfile: speedProfile,
                    emittedRecords: emitted,
                    finalSessionState: state,
                    abortEvent: lastObservedAbortEvent
                )
            }
            publishProjection()
        } else {
            await syncCaptureSamplingMode()
        }

        return ScriptedOpenLoopPlanResult(
            speedProfile: speedProfile,
            emittedRecords: emitted,
            finalSessionState: state,
            abortEvent: lastObservedAbortEvent
        )
    }

    // MARK: - M1b Readiness, Model Switching, Endpoint & Preferences Hooks

    private func evaluateSystemReadiness() async -> EvaluatedSystemReadiness {
        await restorePersistedConfigurationIfNeeded()

        readinessRefreshGeneration &+= 1
        let myRefreshGen = readinessRefreshGeneration
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()
        let currentModelSwitchSeq = modelSwitchSequence
        let currentModelConfigRevision = modelConfigRevision
        let currentBackendInstanceGeneration = backendInstanceGeneration
        let currentBackend = backend
        let currentSelection = savedModelSelection
        let currentEndpoints = endpointConfigurations
        let currentLocale = selectedSpeechLocale
        let currentSpeechOverride = speechAssetsOverride
        var evaluatedOllamaRoutesByID: [UUID: OllamaRouteDescriptor] = [:]
        for endpoint in currentEndpoints where endpoint.preset == .ollama {
            evaluatedOllamaRoutesByID[endpoint.id] = OllamaRouteDescriptor(endpoint: endpoint)
        }

        let refreshVertexID = vertexEndpointIDIfVertex(selection: currentSelection, in: currentEndpoints)
        let refreshVertexProbe = refreshVertexID.map { registerVertexProbeAbortToken(for: $0) }
        defer {
            if let refreshVertexID, let refreshVertexProbe {
                unregisterVertexProbeAbortToken(for: refreshVertexID, runID: refreshVertexProbe.runID)
            }
        }
        let snapshot = await readinessController.evaluate(
            backend: currentBackend,
            selection: currentSelection,
            endpoints: currentEndpoints,
            selectedSpeechLocale: currentLocale,
            speechAssetsOverride: currentSpeechOverride,
            probeAbortToken: refreshVertexProbe?.token ?? .never
        )
        let micAuthState = permissionMonitor.microphoneAuthorizationState()
        let (keychainMode, keychainModeObsSeq) = await modelSwitchController.refreshKeychainModeWithSequence()
        let evalLoggingEnabled: Bool? = hasExplicitEvalRecorder ? await evalRecorder.isEnabled() : nil
        let evaluatedCustomInstructionRevision = customInstructionRevision
        let evaluatedCustomRuleDisclosedGeneration = activeCustomRuleDisclosedGeneration
        let evaluatedActiveCustomRuleCount = activeCustomRules.count
        let rawBadge = await currentBackend.provenance(
            activeCustomRuleCount: evaluatedActiveCustomRuleCount,
            imageAttached: false
        )
        let backendOllamaRoute = await (currentBackend as? any OllamaLocalitySynchronizing)?.ollamaRouteDescriptor()

        return EvaluatedSystemReadiness(
            snapshot: snapshot,
            microphoneAuthorizationState: micAuthState,
            keychainMode: keychainMode,
            evalLoggingEnabled: evalLoggingEnabled,
            rawBadge: rawBadge,
            evaluatedModelSwitchSequence: currentModelSwitchSeq,
            evaluatedModelConfigRevision: currentModelConfigRevision,
            evaluatedBackendInstanceGeneration: currentBackendInstanceGeneration,
            evaluatedCustomInstructionRevision: evaluatedCustomInstructionRevision,
            evaluatedCustomRuleDisclosedGeneration: evaluatedCustomRuleDisclosedGeneration,
            evaluatedActiveCustomRuleCount: evaluatedActiveCustomRuleCount,
            refreshGeneration: myRefreshGen,
            keychainModeObservationSequence: keychainModeObsSeq,
            evaluatedOllamaRoutesByID: evaluatedOllamaRoutesByID,
            backendOllamaRoute: backendOllamaRoute
        )
    }

    private func adoptFresherSameRouteOllamaLocalitiesFromSupersededReadiness(
        _ evaluated: EvaluatedSystemReadiness,
        shouldPublish: Bool,
        expectedStopBarrier: StopBarrierSnapshot?
    ) async {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        var filteredStatuses: [UUID: OllamaLocalityStatus] = [:]
        var filteredSequences: [UUID: UInt64] = [:]
        for endpoint in endpointConfigurations where endpoint.preset == .ollama {
            let currentRoute = OllamaRouteDescriptor(endpoint: endpoint)
            guard evaluated.evaluatedOllamaRoutesByID[endpoint.id] == currentRoute else {
                continue
            }
            if let status = evaluated.snapshot.ollamaLocalityStatuses[endpoint.id] {
                filteredStatuses[endpoint.id] = status
            }
            if let seq = evaluated.snapshot.ollamaLocalityObservationSequences[endpoint.id] {
                filteredSequences[endpoint.id] = seq
            }
        }
        let activeEndpointID: UUID? = {
            if case .configuredEndpoint(let id) = savedModelSelection {
                return id
            }
            return nil
        }()
        let previousActiveLocality = activeAdoptedOllamaLocality()
        let mergeResult = mergeOllamaLocalities(
            filteredStatuses,
            for: endpointConfigurations,
            observationSequences: filteredSequences,
            previousEndpoints: endpointConfigurations
        )
        let keychainModeChanged = adoptKeychainPersistenceMode(
            evaluated.keychainMode,
            observationSequence: evaluated.keychainModeObservationSequence
        )
        let structuralExternalGateLocality: OllamaLocalityStatus? = {
            guard evaluated.evaluatedModelSwitchSequence == modelSwitchSequence,
                  evaluated.evaluatedModelConfigRevision == modelConfigRevision,
                  evaluated.evaluatedBackendInstanceGeneration == backendInstanceGeneration,
                  case .requiresExternalRouteAcknowledgement(let gateLocality) = evaluated.snapshot.backendReadiness else {
                return nil
            }
            if evaluated.snapshot.activeOllamaGate?.isRouteMismatch == true
                || evaluated.snapshot.activeOllamaGate == nil {
                return gateLocality
            }
            return nil
        }()
        let activeLocalityAccepted = activeEndpointID.map { mergeResult.acceptedEndpointIDs.contains($0) } ?? false
        let activeLocalityChanged = (previousActiveLocality != activeAdoptedOllamaLocality())
        var backendIndependentReportChanged = false
        if evaluated.evaluatedModelSwitchSequence == modelSwitchSequence
            && evaluated.evaluatedModelConfigRevision == modelConfigRevision
            && evaluated.evaluatedBackendInstanceGeneration == backendInstanceGeneration {
            activeBackendOllamaRoute = (backend is any OllamaLocalitySynchronizing) ? .some(evaluated.backendOllamaRoute) : nil
        }
        if evaluated.evaluatedModelSwitchSequence == modelSwitchSequence,
           evaluated.evaluatedBackendInstanceGeneration == backendInstanceGeneration,
           let activeEndpointID,
           let activeEndpoint = endpointConfigurations.first(where: { $0.id == activeEndpointID }),
           activeEndpoint.preset == .ollama,
           backend is any OllamaLocalitySynchronizing,
           evaluated.evaluatedOllamaRoutesByID[activeEndpointID] == OllamaRouteDescriptor(endpoint: activeEndpoint) {
            backendIndependentReportChanged = updateActiveBackendIndependentExternalOllamaReport(
                from: evaluated.snapshot.activeOllamaGate,
                endpoints: endpointConfigurations,
                isSameBackendAndRoute: true
            )
        }
        if activeLocalityChanged || structuralExternalGateLocality != nil || backendIndependentReportChanged {
            let liveImageAttached = liveBadgeImageAttached()
            rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
            var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
                rawProvenanceBadge,
                selection: savedModelSelection,
                endpoints: endpointConfigurations,
                imageAttached: liveImageAttached
            )
            if let gateLocality = structuralExternalGateLocality {
                updatedBadge = Self.applyingExternalRouteWarning(
                    updatedBadge,
                    locality: gateLocality,
                    imageAttached: liveImageAttached
                )
            }
            provenanceBadge = updatedBadge
        }
        let forcedExternalGateLocality = structuralExternalGateLocality
            ?? activeUnacknowledgedBackendIndependentExternalOllamaLocality()
        var didTransitionState = false
        if activeUnacknowledgedExternalOllamaLocality() != nil || forcedExternalGateLocality != nil {
            if activeLocalityAccepted,
               evaluated.snapshot.activeOllamaGate?.endpointID == activeEndpointID {
                latestUnacknowledgedRouteUnderlyingReadiness = evaluated.snapshot.activeOllamaGate?.underlyingBackendReadiness
            }
            if forcedExternalGateLocality != nil || activeLocalityAccepted || activeLocalityChanged || backendIndependentReportChanged || state == .thinking || state == .acting {
                let expectedActiveEndpointID = activeEndpointID
                let expectedActiveRoute = activeEndpointID.flatMap { id in
                    endpointConfigurations.first(where: { $0.id == id }).map {
                        OllamaRouteDescriptor(endpoint: $0)
                    }
                }
                let stateBeforeCutoff = state
                let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                    stopBarrier: expectedStopBarrier,
                    canTransitionNonActiveState: shouldPublish
                        && (structuralExternalGateLocality != nil || activeLocalityAccepted || activeLocalityChanged || backendIndependentReportChanged)
                        && !state.isPaused
                        && state != .stopped,
                    forceGateLocality: forcedExternalGateLocality,
                    stillCurrent: {
                        if let expectedStopBarrier, !self.isStopBarrierCurrent(expectedStopBarrier) {
                            return false
                        }
                        if structuralExternalGateLocality != nil {
                            return evaluated.evaluatedModelSwitchSequence == self.modelSwitchSequence
                                && evaluated.evaluatedModelConfigRevision == self.modelConfigRevision
                                && evaluated.evaluatedBackendInstanceGeneration == self.backendInstanceGeneration
                        }
                        guard let expectedActiveEndpointID,
                              let expectedActiveRoute,
                              case .configuredEndpoint(let currentActiveID) = self.savedModelSelection,
                              currentActiveID == expectedActiveEndpointID,
                              let currentEndpoint = self.endpointConfigurations.first(where: { $0.id == currentActiveID }),
                              currentEndpoint.preset == .ollama,
                              !currentEndpoint.externalRouteAcknowledged,
                              OllamaRouteDescriptor(endpoint: currentEndpoint) == expectedActiveRoute,
                              (self.activeUnacknowledgedExternalOllamaLocality() != nil
                                  || self.activeUnacknowledgedBackendIndependentExternalOllamaLocality() != nil) else {
                            return false
                        }
                        return true
                    }
                )
                didTransitionState = (state != stateBeforeCutoff)
                if activeLocalityChanged || activeLocalityAccepted {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                }
                if handledEarly {
                    return
                }
            }
        } else {
            if activeLocalityChanged && activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil {
                latestUnacknowledgedRouteUnderlyingReadiness = nil
            }
            if activeLocalityChanged || activeLocalityAccepted {
                await syncActiveBackendOllamaLocalityIfNeeded()
            }
        }
        if didTransitionState || ((mergeResult.didChange || keychainModeChanged || structuralExternalGateLocality != nil || backendIndependentReportChanged) && shouldPublish) {
            let writtenStateGen = stateTransitionGeneration
            let postMergeLocalityRev = activeOllamaLocalityRevision
            await syncCaptureSamplingMode()
            if (expectedStopBarrier.map { isStopBarrierCurrent($0) } ?? true),
               stateTransitionGeneration == writtenStateGen,
               activeOllamaLocalityRevision == postMergeLocalityRev {
                publishProjection()
            }
        }
    }

    @discardableResult
    private func applyEvaluatedSystemReadiness(
        _ evaluated: EvaluatedSystemReadiness,
        shouldPublish: Bool,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async -> EvaluatedReadinessApplyResult {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return EvaluatedReadinessApplyResult(applied: false, activeLocalityAccepted: false)
        }
        guard evaluated.evaluatedModelSwitchSequence == modelSwitchSequence,
              evaluated.evaluatedModelConfigRevision == modelConfigRevision,
              evaluated.evaluatedBackendInstanceGeneration == backendInstanceGeneration else {
            await adoptFresherSameRouteOllamaLocalitiesFromSupersededReadiness(
                evaluated,
                shouldPublish: shouldPublish,
                expectedStopBarrier: expectedStopBarrier
            )
            return EvaluatedReadinessApplyResult(applied: false, activeLocalityAccepted: false)
        }
        let activeEndpointID: UUID? = {
            if case .configuredEndpoint(let id) = savedModelSelection {
                return id
            }
            return nil
        }()

        let activeEndpointHasStaleOllamaObservation: () -> Bool = {
            guard let activeEndpointID,
                  self.endpointConfigurations.first(where: { $0.id == activeEndpointID })?.preset == .ollama else {
                return false
            }
            if let latestAccepted = self.latestAdoptedOllamaLocalitySequenceByEndpointID[activeEndpointID] {
                if let incomingSeq = evaluated.snapshot.ollamaLocalityObservationSequences[activeEndpointID],
                   incomingSeq < latestAccepted {
                    return true
                }
                if let gate = evaluated.snapshot.activeOllamaGate,
                   gate.endpointID == activeEndpointID,
                   let gateSeq = gate.localityObservationSequence,
                   gateSeq < latestAccepted {
                    return true
                }
            }
            if let gate = evaluated.snapshot.activeOllamaGate,
               gate.endpointID == activeEndpointID,
               let backendProbeSeq = gate.backendReadinessObservationSequence,
               backendProbeSeq < self.latestAdoptedBackendReadinessSequence {
                return true
            }
            return false
        }

        let evaluatedStillCurrentForReturn: () -> Bool = {
            evaluated.refreshGeneration == self.readinessRefreshGeneration
                && evaluated.evaluatedModelSwitchSequence == self.modelSwitchSequence
                && evaluated.evaluatedModelConfigRevision == self.modelConfigRevision
                && evaluated.evaluatedBackendInstanceGeneration == self.backendInstanceGeneration
                && !activeEndpointHasStaleOllamaObservation()
                && (expectedStopBarrier.map { self.isStopBarrierCurrent($0) } ?? true)
        }

        if evaluated.refreshGeneration != readinessRefreshGeneration
            || activeEndpointHasStaleOllamaObservation() {
            await adoptFresherSameRouteOllamaLocalitiesFromSupersededReadiness(
                evaluated,
                shouldPublish: shouldPublish,
                expectedStopBarrier: expectedStopBarrier
            )
            return EvaluatedReadinessApplyResult(applied: false, activeLocalityAccepted: false)
        }

        latestReadinessSnapshot = evaluated.snapshot
        permissionStatuses = evaluated.snapshot.permissionStatuses
        microphoneAuthorizationState = evaluated.microphoneAuthorizationState
        hasAudioInputDevice = evaluated.snapshot.hasAudioInputDevice
        supportedSpeechLocales = evaluated.snapshot.speech.supportedLocales
        installedSpeechLocales = evaluated.snapshot.speech.installedLocales
        let previousActiveLocality = activeAdoptedOllamaLocality()
        let mergeResult = mergeOllamaLocalities(
            evaluated.snapshot.ollamaLocalityStatuses,
            for: endpointConfigurations,
            observationSequences: evaluated.snapshot.ollamaLocalityObservationSequences,
            previousEndpoints: endpointConfigurations
        )
        let activeLocalityAccepted = activeEndpointID.map { mergeResult.acceptedEndpointIDs.contains($0) } ?? false
        let activeLocalityChanged = (previousActiveLocality != activeAdoptedOllamaLocality())
        adoptKeychainPersistenceMode(
            evaluated.keychainMode,
            observationSequence: evaluated.keychainModeObservationSequence
        )
        if let evalLoggingEnabled = evaluated.evalLoggingEnabled {
            isEvalJSONLLoggingEnabled = evalLoggingEnabled
        }
        let structuralExternalGateLocality: OllamaLocalityStatus? = {
            guard evaluated.evaluatedModelSwitchSequence == modelSwitchSequence,
                  evaluated.evaluatedModelConfigRevision == modelConfigRevision,
                  evaluated.evaluatedBackendInstanceGeneration == backendInstanceGeneration,
                  case .requiresExternalRouteAcknowledgement(let gateLocality) = evaluated.snapshot.backendReadiness else {
                return nil
            }
            if evaluated.snapshot.activeOllamaGate?.isRouteMismatch == true
                || evaluated.snapshot.activeOllamaGate == nil {
                return gateLocality
            }
            return nil
        }()
        activeBackendOllamaRoute = (backend is any OllamaLocalitySynchronizing) ? .some(evaluated.backendOllamaRoute) : nil
        let isSameBackendAndRouteForApply: Bool = {
            guard let activeEndpointID,
                  let activeEndpoint = endpointConfigurations.first(where: { $0.id == activeEndpointID }),
                  activeEndpoint.preset == .ollama else {
                return true
            }
            return evaluated.evaluatedOllamaRoutesByID[activeEndpointID] == OllamaRouteDescriptor(endpoint: activeEndpoint)
        }()
        updateActiveBackendIndependentExternalOllamaReport(
            from: evaluated.snapshot.activeOllamaGate,
            endpoints: endpointConfigurations,
            isSameBackendAndRoute: isSameBackendAndRouteForApply
        )
        let forcedExternalGateLocality = structuralExternalGateLocality
            ?? activeUnacknowledgedBackendIndependentExternalOllamaLocality()
        let badgeBase: ProvenanceBadge
        if evaluated.evaluatedCustomInstructionRevision == customInstructionRevision
            && evaluated.evaluatedCustomRuleDisclosedGeneration == activeCustomRuleDisclosedGeneration
            && evaluated.evaluatedActiveCustomRuleCount == activeCustomRules.count {
            rawProvenanceBadge = evaluated.rawBadge
            badgeBase = evaluated.rawBadge
        } else {
            let syncedRawBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
            rawProvenanceBadge = syncedRawBadge
            badgeBase = syncedRawBadge
        }
        let liveImageAttached = liveBadgeImageAttached()
        var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
            badgeBase,
            selection: savedModelSelection,
            endpoints: endpointConfigurations,
            imageAttached: liveImageAttached
        )
        if case .requiresExternalRouteAcknowledgement(let gateLocality) = evaluated.snapshot.backendReadiness,
           (forcedExternalGateLocality != nil || activeUnacknowledgedExternalOllamaLocality() != nil) {
            updatedBadge = Self.applyingExternalRouteWarning(
                updatedBadge,
                locality: gateLocality,
                imageAttached: liveImageAttached
            )
        }
        provenanceBadge = updatedBadge

        if activeUnacknowledgedExternalOllamaLocality() != nil || forcedExternalGateLocality != nil {
            if activeLocalityAccepted,
               evaluated.snapshot.activeOllamaGate?.endpointID == activeEndpointID {
                latestUnacknowledgedRouteUnderlyingReadiness = evaluated.snapshot.activeOllamaGate?.underlyingBackendReadiness
            }
            let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                stopBarrier: expectedStopBarrier,
                canTransitionNonActiveState: shouldPublish && !state.isPaused && state != .stopped,
                forceGateLocality: forcedExternalGateLocality,
                stillCurrent: {
                    evaluated.evaluatedModelSwitchSequence == self.modelSwitchSequence
                        && evaluated.evaluatedModelConfigRevision == self.modelConfigRevision
                        && evaluated.evaluatedBackendInstanceGeneration == self.backendInstanceGeneration
                }
            )
            if activeLocalityChanged || activeLocalityAccepted {
                await syncActiveBackendOllamaLocalityIfNeeded()
            }
            if handledEarly {
                let stillCurrent = evaluatedStillCurrentForReturn()
                return EvaluatedReadinessApplyResult(
                    applied: stillCurrent,
                    activeLocalityAccepted: activeLocalityAccepted && stillCurrent
                )
            }
        } else {
            latestUnacknowledgedRouteUnderlyingReadiness = nil
            if activeLocalityChanged || activeLocalityAccepted {
                await syncActiveBackendOllamaLocalityIfNeeded()
            }
        }

        guard shouldPublish else {
            let stillCurrent = evaluatedStillCurrentForReturn()
            return EvaluatedReadinessApplyResult(
                applied: stillCurrent,
                activeLocalityAccepted: activeLocalityAccepted && stillCurrent
            )
        }
        await syncCaptureSamplingMode()
        guard evaluatedStillCurrentForReturn() else {
            return EvaluatedReadinessApplyResult(applied: false, activeLocalityAccepted: false)
        }
        publishProjection()
        return EvaluatedReadinessApplyResult(applied: true, activeLocalityAccepted: activeLocalityAccepted)
    }

    @discardableResult
    public func refreshSystemReadiness() async -> SystemReadinessSnapshot {
        let evaluated = await evaluateSystemReadiness()
        await applyEvaluatedSystemReadiness(evaluated, shouldPublish: true)
        return evaluated.snapshot
    }

    internal func refreshSystemReadinessIfStopBarrierCurrent(
        _ expectedStopBarrier: StopBarrierSnapshot
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        let evaluated = await evaluateSystemReadiness()
        guard isStopBarrierCurrent(expectedStopBarrier) else {
            return
        }
        await applyEvaluatedSystemReadiness(
            evaluated,
            shouldPublish: true,
            expectedStopBarrier: expectedStopBarrier
        )
    }

    public func openPrivacyOrSystemSettings(
        for target: SettingsNavigationTarget,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        readinessController.openSettings(for: target)
    }

    public func requestSpeechPackInstall(
        locale: String,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        let normalizedLocale = SystemReadinessController.normalizedLocaleIdentifier(locale)
        let canonicalLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(normalizedLocale)
        if speechPackInstallProgressByLocale[canonicalLocale]?.phase == .downloading {
            return
        }

        let installToken = UUID()
        activeSpeechInstallTokensByLocale[canonicalLocale] = installToken
        speechPackInstallProgressByLocale[canonicalLocale] = SpeechLocaleInstallProgress(
            localeIdentifier: canonicalLocale,
            phase: .downloading,
            completedBytes: nil,
            totalBytes: nil,
            fractionCompleted: 0.0,
            errorDescription: nil
        )
        publishProjection()

        let weakSelf = WeakSendableBox(self)
        let currentOverride = speechAssetsOverride
        let startedState = state
        let startedVoiceActivationGen = voiceActivationGeneration
        let startedTurnGen = turnGeneration
        let startedStateTransitionGen = stateTransitionGeneration
        let startedAbortEpoch = lastHandledAbortEpoch
        let startedAbortControllerEpoch = abortController.currentEpoch()
        let outcome = await readinessController.requestSpeechPackInstall(
            locale: normalizedLocale,
            speechAssetsOverride: currentOverride
        ) { progress in
            guard let coordinator = weakSelf.value else {
                return
            }
            Task {
                await coordinator.recordIntermediateSpeechInstallProgress(
                    progress,
                    installToken: installToken
                )
            }
        }

        if activeSpeechInstallTokensByLocale[canonicalLocale] == installToken {
            activeSpeechInstallTokensByLocale.removeValue(forKey: canonicalLocale)
        }
        supportedSpeechLocales = outcome.supportedLocales
        installedSpeechLocales = outcome.installedLocales
        if let latestProgress = outcome.latestProgress {
            speechPackInstallProgressByLocale[canonicalLocale] = latestProgress
        }

        let missingLocaleMatchesIfSpeechAssetPaused: Bool
        if case .paused(.speechAssetMissing(let missingLocale)) = state {
            missingLocaleMatchesIfSpeechAssetPaused =
                (SpeechReadinessProbe.canonicalLocaleIdentifier(missingLocale) == canonicalLocale)
        } else {
            missingLocaleMatchesIfSpeechAssetPaused = true
        }

        let canTransitionSessionState = isStopBarrierCurrent(myStopBarrier)
            && (voiceActivationGeneration == startedVoiceActivationGen)
            && (turnGeneration == startedTurnGen)
            && (stateTransitionGeneration == startedStateTransitionGen)
            && (lastHandledAbortEpoch == startedAbortEpoch)
            && (abortController.currentEpoch() == startedAbortControllerEpoch)
            && (state == startedState)
            && (state != .stopped)
            && missingLocaleMatchesIfSpeechAssetPaused
            && (SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale) == canonicalLocale)

        guard canTransitionSessionState else {
            publishProjection()
            return
        }

        if outcome.isInstalled {
            if case .paused(.speechAssetMissing(let missingLocale)) = state,
               SpeechReadinessProbe.canonicalLocaleIdentifier(missingLocale) == canonicalLocale {
                await activateVoiceModality(
                    isUserInitiated: false,
                    expectedStopBarrier: myStopBarrier,
                    requiredPausedReasonToClear: .speechAssetMissing(localeIdentifier: missingLocale)
                )
                return
            }
        } else if let pauseState = outcome.resultingVoicePauseState {
            state = pauseState
        }
        await syncCaptureSamplingMode()
        publishProjection()
    }

    public func startWithTextOnly(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        refreshCachedPermissions()
        hasCompletedInitialOnboarding = true
        await performSwitchToTextModality(expectedStopBarrier: myStopBarrier)
        guard isStopBarrierCurrent(myStopBarrier) else { return }
        if state != .thinking && state != .acting {
            state = .idle
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier) else { return }
            publishProjection()
        }
    }

    public func selectModel(
        _ selection: SavedModelSelection,
        expectedStopBarrier: StopBarrierSnapshot? = nil,
        uiDesiredSelectionSeq: UInt64? = nil
    ) async {
        defer {
            if let uiDesiredSelectionSeq {
                vertexSelectionRegistry.endSelectionIntent(seq: uiDesiredSelectionSeq)
            }
        }
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        let directIntentSeq: UInt64?
        if uiDesiredSelectionSeq == nil {
            directIntentSeq = vertexSelectionRegistry.beginDirectSelectionIntent(selection)
        } else {
            directIntentSeq = nil
        }
        defer {
            if let directIntentSeq {
                vertexSelectionRegistry.endSelectionIntent(seq: directIntentSeq)
            }
        }
        let effectiveIntentSeq = uiDesiredSelectionSeq ?? directIntentSeq
        // Cut off any active turn and flush local motor emission synchronously BEFORE the first suspension
        // point so zero stale actions can leak while persisting or instantiating the new backend.
        let preSwitchState = state
        let wasTurnInFlight = (preSwitchState == .thinking || preSwitchState == .acting)
        let wasPaused = preSwitchState.isPaused
        let outgoingBackend = backend
        let preSwitchSelection = savedModelSelection
        let immediateModelChanged = (selection != preSwitchSelection)
            || !ModelSwitchController.backendMatchesSelection(backend: outgoingBackend, selection: selection)
        if selection != preSwitchSelection {
            cancelInFlightVertexProbes(notMatching: selection)
        }

        var hadComposerHold = false
        var didCutOffSynchronously = false
        var detachedVoiceSession: DetachedVoiceSessionForTeardown? = nil
        var preCutoffCancelTask: Task<Void, Never>? = nil
        var cutoffPlaybackID: UUID? = nil

        if wasTurnInFlight || (wasPaused && immediateModelChanged) {
            detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
            let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
            advancePastContiguousReceivedIgnoredLegacyEpochs()
            lastObservedAbortEvent = abortEvent
            abortController.setActingState(false)
            turnGeneration &+= 1
            planRevision &+= 1
            preCutoffCancelTask = spawnBackendCancellation(for: outgoingBackend)
            hadComposerHold = composerTypingState.holdsMotor
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            discardAllUnfinalizedAssistantPreviews()
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            didCutOffSynchronously = true
            cutoffPlaybackID = activeTTSPlaybackID
            cancelLocalTTSStateSynchronously()
        }

        let expectedTurnGenerationAfterPreCutoff = turnGeneration
        let expectedStateTransitionGenerationAfterPreCutoff = stateTransitionGeneration
        let preCutoffStateForReconcile: SessionState = didCutOffSynchronously ? .paused(.modelChanged) : preSwitchState
        let cutoffTTSGen = ttsPlaybackGeneration

        modelSwitchSequence &+= 1
        let switchGeneration = modelSwitchSequence
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        if didCutOffSynchronously {
            if hadComposerHold {
                await motorExecutor.setComposerMotorHold(false)
                guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                    if let detachedVoiceSession {
                        await completeVoiceSessionTeardown(detachedVoiceSession)
                    }
                    await reconcileBehindControllerOnPreCommitAbort(
                        switchGeneration: switchGeneration,
                        stopBarrier: myStopBarrier,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
            }
            retireCurrentSpeechSession()
            if turnGeneration == expectedTurnGenerationAfterPreCutoff
                && stateTransitionGeneration == expectedStateTransitionGenerationAfterPreCutoff {
                await clearSpeculativePreviewIfNeeded()
            }
            if let detachedVoiceSession {
                await completeVoiceSessionTeardown(detachedVoiceSession)
            }
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
                return
            }
            if turnGeneration == expectedTurnGenerationAfterPreCutoff
                && stateTransitionGeneration == expectedStateTransitionGenerationAfterPreCutoff {
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                    await reconcileBehindControllerOnPreCommitAbort(
                        switchGeneration: switchGeneration,
                        stopBarrier: myStopBarrier,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
            }
            await stopTTSIfStillMatching(
                expectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                expectedTTSGeneration: cutoffTTSGen,
                expectedPlaybackID: cutoffPlaybackID
            )
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
                return
            }
            if let preCutoffCancelTask {
                await preCutoffCancelTask.value
            }
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
                return
            }
        }

        if !hasRestoredInitialConfiguration, let restoration = initialRestorationTask {
            await restoration.value
            guard isStopBarrierCurrent(myStopBarrier) && switchGeneration == modelSwitchSequence else {
                await reconcileBehindControllerOnPreCommitAbort(
                    switchGeneration: switchGeneration,
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
                return
            }
        }
        hasExplicitModelSelectionOrInjection = true

        let selectVertexID = vertexEndpointIDIfVertex(selection: selection, in: endpointConfigurations)
        let selectVertexProbe = selectVertexID.map { registerVertexProbeAbortToken(for: $0) }
        defer {
            if let selectVertexID, let selectVertexProbe {
                unregisterVertexProbeAbortToken(for: selectVertexID, runID: selectVertexProbe.runID)
            }
        }
        let resolution = await modelSwitchController.selectModel(
            selection,
            activeCustomRuleCount: activeCustomRules.count,
            readinessController: readinessController,
            operationSequence: switchGeneration,
            probeAbortToken: selectVertexProbe?.token ?? .never
        )

        guard switchGeneration == modelSwitchSequence else {
            let needsReconcile: Bool
            if resolution.controllerStateVersion > adoptedControllerStateVersion {
                needsReconcile = true
            } else {
                needsReconcile = await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion
            }
            if needsReconcile {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
            }
            return
        }
        guard resolution.controllerStateVersion > adoptedControllerStateVersion else {
            if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
            }
            return
        }

        let preCommitEndpoints = endpointConfigurations
        let preCommitKeyRevisions = adoptedEndpointKeyRevisions
        let preCommitSelection = savedModelSelection
        let preCommitActiveEndpoint = activeAdoptedEndpointConfig
        let preCommitActiveKeyRevision = activeAdoptedEndpointActiveOriginKeyRevision()
        let preCommitDirectInjectedToken = adoptedDirectInjectedBackendToken
        let outgoingBackendBeforeCommit = backend

        hasAdoptedExplicitModelSelectionOrInjection = true
        hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints || resolution.hasLoadedPersistedEndpoints
        adoptEndpointsConvergenceState(
            hasPending: resolution.hasPendingEndpointsConvergence,
            sequence: resolution.endpointsConvergenceSequence
        )
        hasRestoredInitialConfiguration = hasLoadedPersistedEndpoints
        adoptedControllerStateVersion = resolution.controllerStateVersion
        adoptedSelectionStateVersion = max(adoptedSelectionStateVersion, resolution.selectionStateVersion)
        adoptedDirectInjectedBackendToken = resolution.directInjectedBackendToken
        isFirstLaunchModelDefault = resolution.isFirstLaunchDefault
        savedModelSelection = resolution.selection
        for bumpedID in vertexSelectionRegistry.commitSelection(resolution.selection, upToSeq: effectiveIntentSeq) {
            connectionProbeSequenceByEndpointID[bumpedID, default: 0] &+= 1
        }
        endpointConfigurations = resolution.endpoints
        mergeOllamaLocalities(
            resolution.ollamaLocalityStatuses,
            for: resolution.endpoints,
            observationSequences: resolution.ollamaLocalityObservationSequences,
            previousEndpoints: preCommitEndpoints
        )
        adoptKeychainPersistenceMode(
            resolution.keychainPersistenceMode,
            observationSequence: resolution.keychainModeObservationSequence
        )
        backend = resolution.backend
        activeBackendOllamaRoute = (resolution.backend is any OllamaLocalitySynchronizing) ? .some(resolution.backendOllamaRoute) : nil
        let backendAdoption = adoptBackendIndependentExternalOllamaReport(
            from: resolution,
            selection: resolution.selection,
            endpoints: resolution.endpoints,
            didReplaceBackend: Self.backendsDiffer(outgoingBackendBeforeCommit, resolution.backend)
        )
        let baseBadge = syncingBadgeWithLiveCustomInstructionCount(
            resolution.rawProvenanceBadge ?? resolution.provenanceBadge
        )
        rawProvenanceBadge = baseBadge
        var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
            baseBadge,
            selection: resolution.selection,
            endpoints: resolution.endpoints,
            imageAttached: false
        )
        if resolution.isOllamaRouteMismatch,
           case .requiresExternalRouteAcknowledgement(let gateLocality) = resolution.effectiveReadiness {
            updatedBadge = Self.applyingExternalRouteWarning(updatedBadge, locality: gateLocality)
        }
        provenanceBadge = updatedBadge
        activeAdoptedEndpointConfig = Self.matchingEndpoint(
            for: resolution.selection,
            in: resolution.endpoints
        )
        adoptedEndpointKeyRevisions = resolution.endpointKeyRevisions
        adoptedEndpointActiveOriginKeyRevisions = resolution.endpointActiveOriginKeyRevisions
        invalidateConnectionProbesForEndpointDiffs(
            previousEndpoints: preCommitEndpoints,
            newEndpoints: resolution.endpoints,
            previousKeyRevisions: preCommitKeyRevisions,
            newKeyRevisions: resolution.endpointKeyRevisions
        )
        cancelInFlightVertexProbes(notMatching: resolution.selection)
        modelConfigRevision &+= 1
        readinessRefreshGeneration &+= 1
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        let effectiveReadiness = liveEffectiveReadiness(
            for: resolution,
            backendObservationAccepted: backendAdoption.accepted
        )
        let newActiveKeyRevision = Self.activeEndpointKeyRevision(
            for: resolution.selection,
            in: resolution.endpointActiveOriginKeyRevisions
        )
        let changeSummary = Self.didActiveExecutionConfigChange(
            previousSelection: preCommitSelection,
            previousBackend: outgoingBackendBeforeCommit,
            previousActiveEndpoint: preCommitActiveEndpoint,
            previousActiveKeyRevision: preCommitActiveKeyRevision,
            previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
            newResolution: resolution,
            newActiveKeyRevision: newActiveKeyRevision,
            effectiveLocalities: ollamaLocalityStatuses,
            resolvedEffectiveReadiness: effectiveReadiness,
            hasLiveUnacknowledgedBackendIndependentExternalLocality: activeUnacknowledgedBackendIndependentExternalOllamaLocality() != nil
        )

        let currentBarrier = currentStopBarrier()
        let activeStopOrHardStopPending = hasPendingOrInFlightHardStop(upTo: currentBarrier)
        let barrierChangedSinceStart = !isStopBarrierCurrent(myStopBarrier)
            || hasPendingOrInFlightHardStop(upTo: myStopBarrier)
        let effectiveStopBarrier: StopBarrierSnapshot
        if barrierChangedSinceStart {
            if !activeStopOrHardStopPending
                && (state == .thinking || state == .acting)
                && changeSummary.didChangeExecutionConfig {
                effectiveStopBarrier = currentBarrier
            } else {
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
                await syncActiveBackendOllamaLocalityIfNeeded()
                await syncCaptureSamplingMode()
                if switchGeneration == modelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: switchGeneration,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
                if switchGeneration == modelSwitchSequence,
                   adoptedControllerStateVersion == resolution.controllerStateVersion {
                    publishProjection()
                }
                return
            }
        } else {
            effectiveStopBarrier = myStopBarrier
        }

        let stateUnchangedSincePreCutoff = !barrierChangedSinceStart
            && (turnGeneration == expectedTurnGenerationAfterPreCutoff)
            && (stateTransitionGeneration == expectedStateTransitionGenerationAfterPreCutoff)
        var reconcileBaseline = (
            state: preCutoffStateForReconcile,
            turnGen: expectedTurnGenerationAfterPreCutoff,
            stateGen: expectedStateTransitionGenerationAfterPreCutoff
        )

        if stateUnchangedSincePreCutoff {
            if didCutOffSynchronously {
                state = .paused(.modelChanged)
                requiresFreshObservationOnResume = true
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            } else {
                let transition = ModelSwitchTransitionDecision.evaluate(
                    previousState: preSwitchState,
                    previousSelection: preCommitSelection,
                    previousBackendID: outgoingBackendBeforeCommit.id,
                    newSelection: resolution.selection,
                    newBackendID: resolution.backend.id,
                    newBackendReadiness: effectiveReadiness,
                    restingFallbackState: restingStateForCurrentModality()
                )

                if transition.shouldCancelActiveTurnAndFlushMotor {
                    let lateDetachedVoiceSession = beginVoiceSessionTeardownSynchronously()
                    let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
                    lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
                    advancePastContiguousReceivedIgnoredLegacyEpochs()
                    lastObservedAbortEvent = abortEvent
                    abortController.setActingState(false)
                    turnGeneration &+= 1
                    planRevision &+= 1
                    let cancelTask = spawnBackendCancellation(for: outgoingBackendBeforeCommit)
                    let cutoffTurnGen = turnGeneration
                    let cutoffStateGen = stateTransitionGeneration
                    reconcileBaseline = (state: preSwitchState, turnGen: cutoffTurnGen, stateGen: cutoffStateGen)
                    let cutoffPlaybackID = activeTTSPlaybackID
                    cancelLocalTTSStateSynchronously()
                    let cutoffTTSGen = ttsPlaybackGeneration
                    retireCurrentSpeechSession()
                    if turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen {
                        await clearSpeculativePreviewIfNeeded()
                    }
                    await completeVoiceSessionTeardown(lateDetachedVoiceSession)
                    guard isStopBarrierCurrent(effectiveStopBarrier)
                        && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                        && switchGeneration == modelSwitchSequence
                        && adoptedControllerStateVersion == resolution.controllerStateVersion else {
                        if switchGeneration == modelSwitchSequence,
                           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                            await reconcileLateCommittedControllerState(
                                stopBarrier: myStopBarrier,
                                expectedModelSwitchSequence: switchGeneration,
                                initialPreOpState: reconcileBaseline.state,
                                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                            )
                        }
                        return
                    }
                    await stopTTSIfStillMatching(
                        expectedTurnGeneration: cutoffTurnGen,
                        expectedTTSGeneration: cutoffTTSGen,
                        expectedPlaybackID: cutoffPlaybackID
                    )
                    guard isStopBarrierCurrent(effectiveStopBarrier)
                        && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                        && switchGeneration == modelSwitchSequence
                        && adoptedControllerStateVersion == resolution.controllerStateVersion else {
                        if switchGeneration == modelSwitchSequence,
                           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                            await reconcileLateCommittedControllerState(
                                stopBarrier: myStopBarrier,
                                expectedModelSwitchSequence: switchGeneration,
                                initialPreOpState: reconcileBaseline.state,
                                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                            )
                        }
                        return
                    }
                    await cancelTask.value
                    guard isStopBarrierCurrent(effectiveStopBarrier)
                        && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                        && switchGeneration == modelSwitchSequence
                        && adoptedControllerStateVersion == resolution.controllerStateVersion else {
                        if switchGeneration == modelSwitchSequence,
                           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                            await reconcileLateCommittedControllerState(
                                stopBarrier: myStopBarrier,
                                expectedModelSwitchSequence: switchGeneration,
                                initialPreOpState: reconcileBaseline.state,
                                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                            )
                        }
                        return
                    }
                    guard turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen else {
                        let postTeardownStateGen = stateTransitionGeneration
                        await syncCaptureSamplingMode()
                        if switchGeneration == modelSwitchSequence,
                           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                            await reconcileLateCommittedControllerState(
                                stopBarrier: myStopBarrier,
                                expectedModelSwitchSequence: switchGeneration,
                                initialPreOpState: reconcileBaseline.state,
                                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                            )
                            return
                        }
                        guard isStopBarrierCurrent(effectiveStopBarrier)
                            && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                            && switchGeneration == modelSwitchSequence
                            && adoptedControllerStateVersion == resolution.controllerStateVersion
                            && stateTransitionGeneration == postTeardownStateGen else { return }
                        publishProjection()
                        return
                    }
                }

                state = transition.nextSessionState
                requiresFreshObservationOnResume = transition.requiresFreshObservationOnResume
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            }
        } else if state.isPaused || state == .stopped {
            // Preserve newer paused or stopped state untouched while keeping updated model config.
        } else if state == .thinking || state == .acting {
            if changeSummary.didChangeExecutionConfig {
                let lateDetachedVoiceSession = beginVoiceSessionTeardownSynchronously()
                let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
                lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
                advancePastContiguousReceivedIgnoredLegacyEpochs()
                lastObservedAbortEvent = abortEvent
                abortController.setActingState(false)
                turnGeneration &+= 1
                planRevision &+= 1
                let cancelTask = spawnBackendCancellation(for: outgoingBackendBeforeCommit)
                let cutoffTurnGen = turnGeneration
                let lateHadComposerHold = composerTypingState.holdsMotor
                composerTypingState = .inactive
                resumeAllComposerHoldWaiters()
                discardAllUnfinalizedAssistantPreviews()
                state = .paused(.modelChanged)
                let cutoffStateGen = stateTransitionGeneration
                reconcileBaseline = (state: .paused(.modelChanged), turnGen: cutoffTurnGen, stateGen: cutoffStateGen)
                requiresFreshObservationOnResume = true
                let cutoffPlaybackID = activeTTSPlaybackID
                cancelLocalTTSStateSynchronously()
                let cutoffTTSGen = ttsPlaybackGeneration
                retireCurrentSpeechSession()
                if lateHadComposerHold {
                    await motorExecutor.setComposerMotorHold(false)
                    guard isStopBarrierCurrent(effectiveStopBarrier)
                        && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                        && switchGeneration == modelSwitchSequence
                        && adoptedControllerStateVersion == resolution.controllerStateVersion else {
                        await completeVoiceSessionTeardown(lateDetachedVoiceSession)
                        if switchGeneration == modelSwitchSequence,
                           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                            await reconcileLateCommittedControllerState(
                                stopBarrier: myStopBarrier,
                                expectedModelSwitchSequence: switchGeneration,
                                initialPreOpState: reconcileBaseline.state,
                                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                            )
                        }
                        return
                    }
                }
                if turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen {
                    await clearSpeculativePreviewIfNeeded()
                }
                await completeVoiceSessionTeardown(lateDetachedVoiceSession)
                guard isStopBarrierCurrent(effectiveStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                    && switchGeneration == modelSwitchSequence
                    && adoptedControllerStateVersion == resolution.controllerStateVersion else {
                    if switchGeneration == modelSwitchSequence,
                       await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        await reconcileLateCommittedControllerState(
                            stopBarrier: myStopBarrier,
                            expectedModelSwitchSequence: switchGeneration,
                            initialPreOpState: reconcileBaseline.state,
                            initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                            initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                        )
                    }
                    return
                }
                await stopTTSIfStillMatching(
                    expectedTurnGeneration: cutoffTurnGen,
                    expectedTTSGeneration: cutoffTTSGen,
                    expectedPlaybackID: cutoffPlaybackID
                )
                guard isStopBarrierCurrent(effectiveStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                    && switchGeneration == modelSwitchSequence
                    && adoptedControllerStateVersion == resolution.controllerStateVersion else {
                    if switchGeneration == modelSwitchSequence,
                       await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        await reconcileLateCommittedControllerState(
                            stopBarrier: myStopBarrier,
                            expectedModelSwitchSequence: switchGeneration,
                            initialPreOpState: reconcileBaseline.state,
                            initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                            initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                        )
                    }
                    return
                }
                await cancelTask.value
                guard isStopBarrierCurrent(effectiveStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                    && switchGeneration == modelSwitchSequence
                    && adoptedControllerStateVersion == resolution.controllerStateVersion else {
                    if switchGeneration == modelSwitchSequence,
                       await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        await reconcileLateCommittedControllerState(
                            stopBarrier: myStopBarrier,
                            expectedModelSwitchSequence: switchGeneration,
                            initialPreOpState: reconcileBaseline.state,
                            initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                            initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                        )
                    }
                    return
                }
                guard turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen else {
                    let postTeardownStateGen = stateTransitionGeneration
                    await syncCaptureSamplingMode()
                    if switchGeneration == modelSwitchSequence,
                       await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        await reconcileLateCommittedControllerState(
                            stopBarrier: myStopBarrier,
                            expectedModelSwitchSequence: switchGeneration,
                            initialPreOpState: reconcileBaseline.state,
                            initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                            initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                        )
                        return
                    }
                    guard isStopBarrierCurrent(effectiveStopBarrier)
                        && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                        && switchGeneration == modelSwitchSequence
                        && adoptedControllerStateVersion == resolution.controllerStateVersion
                        && stateTransitionGeneration == postTeardownStateGen else { return }
                    publishProjection()
                    return
                }
            } else {
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            }
        } else {
            if let blockingState = SystemReadinessController.sessionState(for: effectiveReadiness) {
                state = blockingState
                requiresFreshObservationOnResume = (blockingState == .paused(.modelChanged))
            }
            reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
        }

        let writtenStateGen = stateTransitionGeneration
        await syncActiveBackendOllamaLocalityIfNeeded()
        await syncCaptureSamplingMode()
        if isStopBarrierCurrent(effectiveStopBarrier),
           !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier),
           switchGeneration == modelSwitchSequence,
           adoptedControllerStateVersion == resolution.controllerStateVersion,
           stateTransitionGeneration == writtenStateGen {
            publishProjection()
        }
        if switchGeneration == modelSwitchSequence,
           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
            await reconcileLateCommittedControllerState(
                stopBarrier: myStopBarrier,
                expectedModelSwitchSequence: switchGeneration,
                initialPreOpState: reconcileBaseline.state,
                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
            )
        }
    }

    private static func sanitizedIncomingEndpointForPreCutoff(
        _ config: EndpointConfiguration,
        existing: EndpointConfiguration?
    ) -> EndpointConfiguration {
        var normalized = config
        if normalized.preset == .ollama {
            if let existing {
                let routeOrPresetChanged = OllamaRouteDescriptor(endpoint: existing)
                    != OllamaRouteDescriptor(endpoint: normalized)
                if routeOrPresetChanged || !existing.externalRouteAcknowledged {
                    normalized.externalRouteAcknowledged = false
                }
            } else {
                normalized.externalRouteAcknowledged = false
            }
        } else if let existing,
                  (existing.modelIdentifier != config.modelIdentifier
                      || existing.canonicalOrigin != config.canonicalOrigin
                      || existing.baseURLString != config.baseURLString
                      || existing.apiStyle != config.apiStyle
                      || existing.modelSpeedTier != config.modelSpeedTier
                      || existing.vertexProjectID != config.vertexProjectID
                      || existing.vertexLocation != config.vertexLocation
                      || existing.openCodeProviderID != config.openCodeProviderID),
                  existing.externalRouteAcknowledged && config.externalRouteAcknowledged {
            normalized.externalRouteAcknowledged = false
        }
        return normalized
    }

    public func upsertEndpointConfiguration(
        _ config: EndpointConfiguration,
        apiKey: String?,
        insertOnlyIfAbsent: Bool = false,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) else { return }

        let existingBeforeEdit = endpointConfigurations.first(where: { $0.id == config.id })
        let shouldSkipPreCutoffForExistingInsertOnly = insertOnlyIfAbsent && (existingBeforeEdit != nil)
        let isNoOpActiveEdit = (existingBeforeEdit != nil)
            && (existingBeforeEdit == Self.sanitizedIncomingEndpointForPreCutoff(config, existing: existingBeforeEdit))
            && (apiKey == nil)
        let preEditSelection = savedModelSelection
        let isEditingActiveEndpoint = (preEditSelection == .configuredEndpoint(endpointID: config.id))
        let preEditState = state
        let wasTurnInFlight = (preEditState == .thinking || preEditState == .acting)
        let outgoingBackend = backend
        var hadComposerHold = false
        var didCutOffActiveTurn = false
        var detachedVoiceSession: DetachedVoiceSessionForTeardown? = nil
        var preCutoffCancelTask: Task<Void, Never>? = nil
        var cutoffPlaybackID: UUID? = nil

        if isEditingActiveEndpoint
            && wasTurnInFlight
            && !shouldSkipPreCutoffForExistingInsertOnly
            && !isNoOpActiveEdit {
            detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
            let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
            advancePastContiguousReceivedIgnoredLegacyEpochs()
            lastObservedAbortEvent = abortEvent
            abortController.setActingState(false)
            turnGeneration &+= 1
            planRevision &+= 1
            preCutoffCancelTask = spawnBackendCancellation(for: outgoingBackend)
            hadComposerHold = composerTypingState.holdsMotor
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            discardAllUnfinalizedAssistantPreviews()
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            didCutOffActiveTurn = true
            cutoffPlaybackID = activeTTSPlaybackID
            cancelLocalTTSStateSynchronously()
        }

        let expectedTurnGenerationAfterPreCutoff = turnGeneration
        let expectedStateTransitionGenerationAfterPreCutoff = stateTransitionGeneration
        let cutoffTTSGen = ttsPlaybackGeneration

        endpointMutationSequence &+= 1
        let editSeq = endpointMutationSequence
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        if didCutOffActiveTurn {
            let preCutoffTurnStillCurrent: () -> Bool = {
                self.turnGeneration == expectedTurnGenerationAfterPreCutoff
                    && self.stateTransitionGeneration == expectedStateTransitionGenerationAfterPreCutoff
            }
            if hadComposerHold {
                await motorExecutor.setComposerMotorHold(false)
                guard isStopBarrierCurrent(myStopBarrier) else {
                    if let detachedVoiceSession {
                        await completeVoiceSessionTeardown(detachedVoiceSession)
                    }
                    return
                }
            }
            if preCutoffTurnStillCurrent() {
                retireCurrentSpeechSession()
                await clearSpeculativePreviewIfNeeded()
            }
            if let detachedVoiceSession {
                await completeVoiceSessionTeardown(detachedVoiceSession)
            }
            guard isStopBarrierCurrent(myStopBarrier) else { return }
            if preCutoffTurnStillCurrent() {
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier) else { return }
            }
            await stopTTSIfStillMatching(
                expectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                expectedTTSGeneration: cutoffTTSGen,
                expectedPlaybackID: cutoffPlaybackID
            )
            guard isStopBarrierCurrent(myStopBarrier) else { return }
            if let preCutoffCancelTask {
                await preCutoffCancelTask.value
            }
            guard isStopBarrierCurrent(myStopBarrier) else { return }
        }

        let entryAdoptedVersion = adoptedControllerStateVersion
        let entryAdoptedState = currentCoordinatorAdoptedModelState()
        let entryCustomInstructionRevision = customInstructionRevision
        let entryCustomRuleDisclosedGeneration = activeCustomRuleDisclosedGeneration
        let entryActiveCustomRuleCount = activeCustomRules.count
        let outcome = await modelSwitchController.upsertEndpointConfiguration(
            config,
            apiKey: apiKey,
            insertOnlyIfAbsent: insertOnlyIfAbsent,
            activeCustomRuleCount: entryActiveCustomRuleCount,
            readinessController: readinessController,
            coordinatorSelection: preEditSelection,
            operationSequence: editSeq,
            coordinatorAdoptedState: entryAdoptedState
        )

        await adoptEndpointUpsertOutcome(
            outcome,
            entryAdoptedVersion: entryAdoptedVersion,
            entryAdoptedState: entryAdoptedState,
            myStopBarrier: myStopBarrier,
            preEditState: preEditState,
            didCutOffActiveTurn: didCutOffActiveTurn,
            expectedTurnGenerationAfterPreCutoff: expectedTurnGenerationAfterPreCutoff,
            expectedStateTransitionGenerationAfterPreCutoff: expectedStateTransitionGenerationAfterPreCutoff,
            entryCustomInstructionRevision: entryCustomInstructionRevision,
            entryCustomRuleDisclosedGeneration: entryCustomRuleDisclosedGeneration,
            entryActiveCustomRuleCount: entryActiveCustomRuleCount
        )
    }

    public func updateEndpointCapabilityOverrides(
        for endpointID: UUID,
        fallbackConfiguration: EndpointConfiguration,
        visionOverride: Bool? = nil,
        structuredJSONOverride: Bool? = nil,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) else { return }

        let existingBeforeEdit = endpointConfigurations.first(where: { $0.id == endpointID })
        let isNoOpActiveEdit: Bool
        if let existingBeforeEdit {
            var candidate = existingBeforeEdit
            if let visionOverride {
                candidate.visionOverride = visionOverride
            }
            if let structuredJSONOverride {
                candidate.structuredJSONOverride = structuredJSONOverride
            }
            isNoOpActiveEdit = (candidate == existingBeforeEdit)
        } else {
            isNoOpActiveEdit = false
        }
        let preEditSelection = savedModelSelection
        let isEditingActiveEndpoint = (preEditSelection == .configuredEndpoint(endpointID: endpointID))
        let preEditState = state
        let wasTurnInFlight = (preEditState == .thinking || preEditState == .acting)
        let outgoingBackend = backend
        var hadComposerHold = false
        var didCutOffActiveTurn = false
        var detachedVoiceSession: DetachedVoiceSessionForTeardown? = nil
        var preCutoffCancelTask: Task<Void, Never>? = nil
        var cutoffPlaybackID: UUID? = nil

        if isEditingActiveEndpoint && wasTurnInFlight && !isNoOpActiveEdit {
            detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
            let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
            advancePastContiguousReceivedIgnoredLegacyEpochs()
            lastObservedAbortEvent = abortEvent
            abortController.setActingState(false)
            turnGeneration &+= 1
            planRevision &+= 1
            preCutoffCancelTask = spawnBackendCancellation(for: outgoingBackend)
            hadComposerHold = composerTypingState.holdsMotor
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            discardAllUnfinalizedAssistantPreviews()
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            didCutOffActiveTurn = true
            cutoffPlaybackID = activeTTSPlaybackID
            cancelLocalTTSStateSynchronously()
        }

        let expectedTurnGenerationAfterPreCutoff = turnGeneration
        let expectedStateTransitionGenerationAfterPreCutoff = stateTransitionGeneration
        let cutoffTTSGen = ttsPlaybackGeneration

        endpointMutationSequence &+= 1
        let editSeq = endpointMutationSequence
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        if didCutOffActiveTurn {
            let preCutoffTurnStillCurrent: () -> Bool = {
                self.turnGeneration == expectedTurnGenerationAfterPreCutoff
                    && self.stateTransitionGeneration == expectedStateTransitionGenerationAfterPreCutoff
            }
            if hadComposerHold {
                await motorExecutor.setComposerMotorHold(false)
                guard isStopBarrierCurrent(myStopBarrier) else {
                    if let detachedVoiceSession {
                        await completeVoiceSessionTeardown(detachedVoiceSession)
                    }
                    return
                }
            }
            if preCutoffTurnStillCurrent() {
                retireCurrentSpeechSession()
                await clearSpeculativePreviewIfNeeded()
            }
            if let detachedVoiceSession {
                await completeVoiceSessionTeardown(detachedVoiceSession)
            }
            guard isStopBarrierCurrent(myStopBarrier) else { return }
            if preCutoffTurnStillCurrent() {
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(myStopBarrier) else { return }
            }
            await stopTTSIfStillMatching(
                expectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                expectedTTSGeneration: cutoffTTSGen,
                expectedPlaybackID: cutoffPlaybackID
            )
            guard isStopBarrierCurrent(myStopBarrier) else { return }
            if let preCutoffCancelTask {
                await preCutoffCancelTask.value
            }
            guard isStopBarrierCurrent(myStopBarrier) else { return }
        }

        let entryAdoptedVersion = adoptedControllerStateVersion
        let entryAdoptedState = currentCoordinatorAdoptedModelState()
        let entryCustomInstructionRevision = customInstructionRevision
        let entryCustomRuleDisclosedGeneration = activeCustomRuleDisclosedGeneration
        let entryActiveCustomRuleCount = activeCustomRules.count
        let outcome = await modelSwitchController.updateEndpointCapabilityOverrides(
            for: endpointID,
            fallbackConfiguration: fallbackConfiguration,
            visionOverride: visionOverride,
            structuredJSONOverride: structuredJSONOverride,
            activeCustomRuleCount: entryActiveCustomRuleCount,
            readinessController: readinessController,
            coordinatorSelection: preEditSelection,
            operationSequence: editSeq,
            coordinatorAdoptedState: entryAdoptedState
        )

        await adoptEndpointUpsertOutcome(
            outcome,
            entryAdoptedVersion: entryAdoptedVersion,
            entryAdoptedState: entryAdoptedState,
            myStopBarrier: myStopBarrier,
            preEditState: preEditState,
            didCutOffActiveTurn: didCutOffActiveTurn,
            expectedTurnGenerationAfterPreCutoff: expectedTurnGenerationAfterPreCutoff,
            expectedStateTransitionGenerationAfterPreCutoff: expectedStateTransitionGenerationAfterPreCutoff,
            entryCustomInstructionRevision: entryCustomInstructionRevision,
            entryCustomRuleDisclosedGeneration: entryCustomRuleDisclosedGeneration,
            entryActiveCustomRuleCount: entryActiveCustomRuleCount
        )
    }

    private func adoptEndpointUpsertOutcome(
        _ outcome: EndpointUpsertOutcome,
        entryAdoptedVersion: UInt64,
        entryAdoptedState: CoordinatorAdoptedModelState,
        myStopBarrier: StopBarrierSnapshot,
        preEditState: SessionState,
        didCutOffActiveTurn: Bool,
        expectedTurnGenerationAfterPreCutoff: UInt64,
        expectedStateTransitionGenerationAfterPreCutoff: UInt64,
        entryCustomInstructionRevision: UInt64? = nil,
        entryCustomRuleDisclosedGeneration: UInt64? = nil,
        entryActiveCustomRuleCount: Int? = nil
    ) async {
        let preCutoffStateForReconcile: SessionState = didCutOffActiveTurn ? .paused(.modelChanged) : preEditState
        guard outcome.controllerStateVersion > adoptedControllerStateVersion else {
            if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preCutoffStateForReconcile,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
            } else if outcome.controllerStateVersion == adoptedControllerStateVersion {
                await adoptSameVersionMetadataAndLocalityIfNeeded(
                    outcomeKeychainMode: outcome.keychainPersistenceMode,
                    outcomeLocalities: outcome.ollamaLocalityStatuses,
                    outcomeLocalitySequences: outcome.ollamaLocalityObservationSequences,
                    outcomeHasLoadedPersistedEndpoints: outcome.hasLoadedPersistedEndpoints,
                    outcomeHasPendingEndpointsConvergence: outcome.hasPendingEndpointsConvergence,
                    outcomeEndpointsConvergenceSequence: outcome.endpointsConvergenceSequence,
                    activeResolution: outcome.activeSelectionResolution,
                    committedVersion: outcome.controllerStateVersion,
                    keychainModeObservationSequence: outcome.keychainModeObservationSequence,
                    myStopBarrier: myStopBarrier,
                    expectedCustomInstructionRevision: entryCustomInstructionRevision,
                    expectedCustomRuleDisclosedGeneration: entryCustomRuleDisclosedGeneration,
                    expectedActiveCustomRuleCount: entryActiveCustomRuleCount
                )
            }
            return
        }
        if (adoptedControllerStateVersion != entryAdoptedVersion
            || currentCoordinatorAdoptedModelState() != entryAdoptedState)
            && outcome.activeSelectionResolution == nil {
            await reconcileLateCommittedControllerState(
                stopBarrier: myStopBarrier,
                initialPreOpState: preCutoffStateForReconcile,
                initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
            )
            return
        }

        let preCommitEndpoints = endpointConfigurations
        let preCommitKeyRevisions = adoptedEndpointKeyRevisions
        let preCommitSelection = savedModelSelection
        let preCommitActiveEndpoint = activeAdoptedEndpointConfig
        let preCommitActiveKeyRevision = activeAdoptedEndpointActiveOriginKeyRevision()
        let preCommitDirectInjectedToken = adoptedDirectInjectedBackendToken
        let outgoingBackendBeforeCommit = backend

        hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints || outcome.hasLoadedPersistedEndpoints
        adoptEndpointsConvergenceState(
            hasPending: outcome.hasPendingEndpointsConvergence,
            sequence: outcome.endpointsConvergenceSequence
        )
        if let activeResolution = outcome.activeSelectionResolution {
            if activeResolution.hasExplicitSelectionMutation {
                hasAdoptedExplicitModelSelectionOrInjection = true
            }
            hasRestoredInitialConfiguration = hasLoadedPersistedEndpoints
                && (activeResolution.hasLoadedPersistedSelection || hasAdoptedExplicitModelSelectionOrInjection)
        }
        adoptedControllerStateVersion = outcome.controllerStateVersion
        adoptedSelectionStateVersion = max(
            adoptedSelectionStateVersion,
            outcome.activeSelectionResolution?.selectionStateVersion ?? outcome.selectionStateVersion
        )
        let committedModelSwitchSequence = modelSwitchSequence
        endpointConfigurations = outcome.endpoints
        let previousActiveLocality = activeAdoptedOllamaLocality()
        let localityChanged = mergeOllamaLocalities(
            outcome.ollamaLocalityStatuses,
            for: outcome.endpoints,
            observationSequences: outcome.ollamaLocalityObservationSequences,
            previousEndpoints: preCommitEndpoints
        ).didChange
        let activeLocalityChanged = (previousActiveLocality != activeAdoptedOllamaLocality())
        adoptKeychainPersistenceMode(
            outcome.keychainPersistenceMode,
            observationSequence: outcome.keychainModeObservationSequence
        )
        adoptedEndpointKeyRevisions = outcome.endpointKeyRevisions
        adoptedEndpointActiveOriginKeyRevisions = outcome.endpointActiveOriginKeyRevisions
        invalidateConnectionProbesForEndpointDiffs(
            previousEndpoints: preCommitEndpoints,
            newEndpoints: outcome.endpoints,
            previousKeyRevisions: preCommitKeyRevisions,
            newKeyRevisions: outcome.endpointKeyRevisions
        )
        var backendObservationAccepted = true
        if let activeResolution = outcome.activeSelectionResolution {
            adoptedDirectInjectedBackendToken = activeResolution.directInjectedBackendToken
            isFirstLaunchModelDefault = activeResolution.isFirstLaunchDefault
            savedModelSelection = activeResolution.selection
            for bumpedID in vertexSelectionRegistry.commitSelection(activeResolution.selection) {
                connectionProbeSequenceByEndpointID[bumpedID, default: 0] &+= 1
            }
            backend = activeResolution.backend
            activeBackendOllamaRoute = (activeResolution.backend is any OllamaLocalitySynchronizing) ? .some(activeResolution.backendOllamaRoute) : nil
            let backendAdoption = adoptBackendIndependentExternalOllamaReport(
                from: activeResolution,
                selection: activeResolution.selection,
                endpoints: activeResolution.endpoints,
                didReplaceBackend: Self.backendsDiffer(outgoingBackendBeforeCommit, activeResolution.backend)
            )
            backendObservationAccepted = backendAdoption.accepted
            let baseBadge = syncingBadgeWithLiveCustomInstructionCount(
                activeResolution.rawProvenanceBadge ?? activeResolution.provenanceBadge
            )
            rawProvenanceBadge = baseBadge
            var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
                baseBadge,
                selection: activeResolution.selection,
                endpoints: activeResolution.endpoints,
                imageAttached: false
            )
            if activeResolution.isOllamaRouteMismatch,
               case .requiresExternalRouteAcknowledgement(let gateLocality) = activeResolution.effectiveReadiness {
                updatedBadge = Self.applyingExternalRouteWarning(updatedBadge, locality: gateLocality)
            }
            provenanceBadge = updatedBadge
            activeAdoptedEndpointConfig = Self.matchingEndpoint(
                for: activeResolution.selection,
                in: activeResolution.endpoints
            )
        } else {
            activeAdoptedEndpointConfig = Self.matchingEndpoint(
                for: savedModelSelection,
                in: outcome.endpoints
            )
            if localityChanged && activeLocalityChanged {
                rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
                provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                    rawProvenanceBadge,
                    selection: savedModelSelection,
                    endpoints: outcome.endpoints,
                    imageAttached: false
                )
            }
        }
        modelConfigRevision &+= 1
        readinessRefreshGeneration &+= 1
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        let currentBarrier = currentStopBarrier()
        let activeStopOrHardStopPending = hasPendingOrInFlightHardStop(upTo: currentBarrier)
        let barrierChangedSinceStart = !isStopBarrierCurrent(myStopBarrier)
            || hasPendingOrInFlightHardStop(upTo: myStopBarrier)
        let effectiveStopBarrier: StopBarrierSnapshot
        if barrierChangedSinceStart {
            let executionConfigChanged: Bool
            if let activeResolution = outcome.activeSelectionResolution {
                let newActiveKeyRevision = Self.activeEndpointKeyRevision(
                    for: activeResolution.selection,
                    in: activeResolution.endpointActiveOriginKeyRevisions
                )
                let resolvedEffectiveReadiness = liveEffectiveReadiness(
                    for: activeResolution,
                    backendObservationAccepted: backendObservationAccepted
                )
                executionConfigChanged = Self.didActiveExecutionConfigChange(
                    previousSelection: preCommitSelection,
                    previousBackend: outgoingBackendBeforeCommit,
                    previousActiveEndpoint: preCommitActiveEndpoint,
                    previousActiveKeyRevision: preCommitActiveKeyRevision,
                    previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                    newResolution: activeResolution,
                    newActiveKeyRevision: newActiveKeyRevision,
                    effectiveLocalities: ollamaLocalityStatuses,
                    resolvedEffectiveReadiness: resolvedEffectiveReadiness,
                    hasLiveUnacknowledgedBackendIndependentExternalLocality: activeUnacknowledgedBackendIndependentExternalOllamaLocality() != nil
                ).didChangeExecutionConfig
            } else {
                executionConfigChanged = activeLocalityChanged && activeUnacknowledgedExternalOllamaLocality() != nil
            }
            if !activeStopOrHardStopPending
                && (state == .thinking || state == .acting)
                && executionConfigChanged {
                effectiveStopBarrier = currentBarrier
            } else {
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
                if activeLocalityChanged || outcome.activeSelectionResolution != nil {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                }
                await syncCaptureSamplingMode()
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: preCutoffStateForReconcile,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
                if modelSwitchSequence == committedModelSwitchSequence,
                   adoptedControllerStateVersion == outcome.controllerStateVersion {
                    publishProjection()
                }
                return
            }
        } else {
            effectiveStopBarrier = myStopBarrier
        }

        var reconcileBaseline = (
            state: preCutoffStateForReconcile,
            turnGen: expectedTurnGenerationAfterPreCutoff,
            stateGen: expectedStateTransitionGenerationAfterPreCutoff
        )
        var didSyncActiveBackendLocality = false
        if let activeResolution = outcome.activeSelectionResolution {
            let preApplyStateGen = stateTransitionGeneration
            let handledEarly = await applyPostCommitActiveResolutionTransition(
                activeResolution: activeResolution,
                backendObservationAccepted: backendObservationAccepted,
                expectedModelSwitchSequence: committedModelSwitchSequence,
                committedControllerStateVersion: outcome.controllerStateVersion,
                stopBarrier: effectiveStopBarrier,
                preOpState: preEditState,
                outgoingBackend: outgoingBackendBeforeCommit,
                previousSelection: preCommitSelection,
                previousActiveEndpoint: preCommitActiveEndpoint,
                previousActiveKeyRevision: preCommitActiveKeyRevision,
                previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                barrierChangedSinceStart: barrierChangedSinceStart,
                didCutOffActiveTurn: didCutOffActiveTurn,
                expectedTurnGenerationAfterPreCutoff: expectedTurnGenerationAfterPreCutoff,
                expectedStateTransitionGenerationAfterPreCutoff: expectedStateTransitionGenerationAfterPreCutoff
            )
            if !handledEarly && stateTransitionGeneration != preApplyStateGen {
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            }
            if handledEarly {
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
        } else if activeLocalityChanged && activeUnacknowledgedExternalOllamaLocality() != nil {
            let preApplyStateGen = stateTransitionGeneration
            let cutoffModelSwitchSeq = committedModelSwitchSequence
            let cutoffAdoptedVersion = outcome.controllerStateVersion
            let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                stopBarrier: effectiveStopBarrier,
                canTransitionNonActiveState: !state.isPaused && state != .stopped,
                stillCurrent: {
                    self.modelSwitchSequence == cutoffModelSwitchSeq
                        && self.adoptedControllerStateVersion == cutoffAdoptedVersion
                }
            )
            if !handledEarly && stateTransitionGeneration != preApplyStateGen {
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            }
            await syncActiveBackendOllamaLocalityIfNeeded()
            didSyncActiveBackendLocality = true
            if handledEarly {
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
        } else if activeLocalityChanged && activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil {
            latestUnacknowledgedRouteUnderlyingReadiness = nil
        }

        let writtenStateGen = stateTransitionGeneration
        if !didSyncActiveBackendLocality && (activeLocalityChanged || outcome.activeSelectionResolution != nil) {
            await syncActiveBackendOllamaLocalityIfNeeded()
        }
        await syncCaptureSamplingMode()
        if modelSwitchSequence == committedModelSwitchSequence,
           adoptedControllerStateVersion == outcome.controllerStateVersion,
           isStopBarrierCurrent(effectiveStopBarrier),
           !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier),
           stateTransitionGeneration == writtenStateGen {
            publishProjection()
        }
        if modelSwitchSequence == committedModelSwitchSequence,
           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
            await reconcileLateCommittedControllerState(
                stopBarrier: myStopBarrier,
                expectedModelSwitchSequence: committedModelSwitchSequence,
                initialPreOpState: reconcileBaseline.state,
                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
            )
        }
    }

    public func acknowledgeExternalRoute(
        for endpointID: UUID,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        guard isStopBarrierCurrent(myStopBarrier) else { return }

        guard let known = endpointConfigurations.first(where: { $0.id == endpointID }),
              known.canonicalOrigin != nil else {
            let entryState = state
            let entryTurnGen = turnGeneration
            let entryStateGen = stateTransitionGeneration
            if hasRestoredInitialConfiguration,
               await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    initialPreOpState: entryState,
                    initialExpectedTurnGeneration: entryTurnGen,
                    initialExpectedStateTransitionGeneration: entryStateGen
                )
            }
            return
        }
        await acknowledgeExternalRoute(
            for: endpointID,
            expectedRoute: OllamaRouteDescriptor(endpoint: known),
            expectedStopBarrier: myStopBarrier
        )
    }

    public func acknowledgeExternalRoute(
        for endpointID: UUID,
        expectedRoute: OllamaRouteDescriptor?,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        guard let expectedRoute, expectedRoute.canonicalOrigin != nil else {
            return
        }
        await performAcknowledgeExternalRoute(
            for: endpointID,
            expectedRoute: expectedRoute,
            myStopBarrier: myStopBarrier
        )
    }

    private func performAcknowledgeExternalRoute(
        for endpointID: UUID,
        expectedRoute: OllamaRouteDescriptor?,
        myStopBarrier: StopBarrierSnapshot
    ) async {
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) else { return }

        let preAckState = state
        let preAckSelection = savedModelSelection
        let expectedTurnGenerationAfterPreCutoff = turnGeneration
        let expectedStateTransitionGenerationAfterPreCutoff = stateTransitionGeneration

        endpointMutationSequence &+= 1
        let ackSeq = endpointMutationSequence
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        let entryAdoptedVersion = adoptedControllerStateVersion
        let entryAdoptedState = currentCoordinatorAdoptedModelState()
        let entryCustomInstructionRevision = customInstructionRevision
        let entryCustomRuleDisclosedGeneration = activeCustomRuleDisclosedGeneration
        let entryActiveCustomRuleCount = activeCustomRules.count
        let outcome = await modelSwitchController.acknowledgeExternalRoute(
            for: endpointID,
            expectedRoute: expectedRoute,
            activeCustomRuleCount: entryActiveCustomRuleCount,
            readinessController: readinessController,
            coordinatorSelection: preAckSelection,
            operationSequence: ackSeq,
            coordinatorAdoptedState: entryAdoptedState
        )

        guard outcome.controllerStateVersion > adoptedControllerStateVersion else {
            if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    initialPreOpState: preAckState,
                    initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                    initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                )
            } else if outcome.controllerStateVersion == adoptedControllerStateVersion {
                await adoptSameVersionMetadataAndLocalityIfNeeded(
                    outcomeKeychainMode: outcome.keychainPersistenceMode,
                    outcomeLocalities: outcome.ollamaLocalityStatuses,
                    outcomeLocalitySequences: outcome.ollamaLocalityObservationSequences,
                    outcomeHasLoadedPersistedEndpoints: outcome.hasLoadedPersistedEndpoints,
                    outcomeHasPendingEndpointsConvergence: outcome.hasPendingEndpointsConvergence,
                    outcomeEndpointsConvergenceSequence: outcome.endpointsConvergenceSequence,
                    activeResolution: outcome.activeSelectionResolution,
                    committedVersion: outcome.controllerStateVersion,
                    keychainModeObservationSequence: outcome.keychainModeObservationSequence,
                    myStopBarrier: myStopBarrier,
                    expectedCustomInstructionRevision: entryCustomInstructionRevision,
                    expectedCustomRuleDisclosedGeneration: entryCustomRuleDisclosedGeneration,
                    expectedActiveCustomRuleCount: entryActiveCustomRuleCount
                )
            }
            return
        }
        if (adoptedControllerStateVersion != entryAdoptedVersion
            || currentCoordinatorAdoptedModelState() != entryAdoptedState)
            && outcome.activeSelectionResolution == nil {
            await reconcileLateCommittedControllerState(
                stopBarrier: myStopBarrier,
                initialPreOpState: preAckState,
                initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
            )
            return
        }

        let preCommitEndpoints = endpointConfigurations
        let preCommitKeyRevisions = adoptedEndpointKeyRevisions
        let preCommitSelection = savedModelSelection
        let preCommitActiveEndpoint = activeAdoptedEndpointConfig
        let preCommitActiveKeyRevision = activeAdoptedEndpointActiveOriginKeyRevision()
        let preCommitDirectInjectedToken = adoptedDirectInjectedBackendToken
        let outgoingBackendBeforeCommit = backend

        hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints || outcome.hasLoadedPersistedEndpoints
        adoptEndpointsConvergenceState(
            hasPending: outcome.hasPendingEndpointsConvergence,
            sequence: outcome.endpointsConvergenceSequence
        )
        if let activeResolution = outcome.activeSelectionResolution {
            if activeResolution.hasExplicitSelectionMutation {
                hasAdoptedExplicitModelSelectionOrInjection = true
            }
            hasRestoredInitialConfiguration = hasLoadedPersistedEndpoints
                && (activeResolution.hasLoadedPersistedSelection || hasAdoptedExplicitModelSelectionOrInjection)
        }
        adoptedControllerStateVersion = outcome.controllerStateVersion
        adoptedSelectionStateVersion = max(
            adoptedSelectionStateVersion,
            outcome.activeSelectionResolution?.selectionStateVersion ?? outcome.selectionStateVersion
        )
        let committedModelSwitchSequence = modelSwitchSequence
        endpointConfigurations = outcome.endpoints
        let previousActiveLocality = activeAdoptedOllamaLocality()
        let localityChanged = mergeOllamaLocalities(
            outcome.ollamaLocalityStatuses,
            for: outcome.endpoints,
            observationSequences: outcome.ollamaLocalityObservationSequences,
            previousEndpoints: preCommitEndpoints
        ).didChange
        let activeLocalityChanged = (previousActiveLocality != activeAdoptedOllamaLocality())
        adoptKeychainPersistenceMode(
            outcome.keychainPersistenceMode,
            observationSequence: outcome.keychainModeObservationSequence
        )
        adoptedEndpointKeyRevisions = outcome.endpointKeyRevisions
        adoptedEndpointActiveOriginKeyRevisions = outcome.endpointActiveOriginKeyRevisions
        invalidateConnectionProbesForEndpointDiffs(
            previousEndpoints: preCommitEndpoints,
            newEndpoints: outcome.endpoints,
            previousKeyRevisions: preCommitKeyRevisions,
            newKeyRevisions: outcome.endpointKeyRevisions
        )

        var backendObservationAccepted = true
        if let activeResolution = outcome.activeSelectionResolution {
            adoptedDirectInjectedBackendToken = activeResolution.directInjectedBackendToken
            isFirstLaunchModelDefault = activeResolution.isFirstLaunchDefault
            savedModelSelection = activeResolution.selection
            for bumpedID in vertexSelectionRegistry.commitSelection(activeResolution.selection) {
                connectionProbeSequenceByEndpointID[bumpedID, default: 0] &+= 1
            }
            backend = activeResolution.backend
            activeBackendOllamaRoute = (activeResolution.backend is any OllamaLocalitySynchronizing) ? .some(activeResolution.backendOllamaRoute) : nil
            let backendAdoption = adoptBackendIndependentExternalOllamaReport(
                from: activeResolution,
                selection: activeResolution.selection,
                endpoints: activeResolution.endpoints,
                didReplaceBackend: Self.backendsDiffer(outgoingBackendBeforeCommit, activeResolution.backend)
            )
            backendObservationAccepted = backendAdoption.accepted
            let baseBadge = syncingBadgeWithLiveCustomInstructionCount(
                activeResolution.rawProvenanceBadge ?? activeResolution.provenanceBadge
            )
            rawProvenanceBadge = baseBadge
            var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
                baseBadge,
                selection: activeResolution.selection,
                endpoints: activeResolution.endpoints,
                imageAttached: false
            )
            if activeResolution.isOllamaRouteMismatch,
               case .requiresExternalRouteAcknowledgement(let gateLocality) = activeResolution.effectiveReadiness {
                updatedBadge = Self.applyingExternalRouteWarning(updatedBadge, locality: gateLocality)
            }
            provenanceBadge = updatedBadge
            activeAdoptedEndpointConfig = Self.matchingEndpoint(
                for: activeResolution.selection,
                in: activeResolution.endpoints
            )
        } else {
            activeAdoptedEndpointConfig = Self.matchingEndpoint(
                for: savedModelSelection,
                in: outcome.endpoints
            )
            if localityChanged && activeLocalityChanged {
                rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
                provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                    rawProvenanceBadge,
                    selection: savedModelSelection,
                    endpoints: outcome.endpoints,
                    imageAttached: false
                )
            }
        }
        modelConfigRevision &+= 1
        readinessRefreshGeneration &+= 1
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()

        let currentBarrier = currentStopBarrier()
        let activeStopOrHardStopPending = hasPendingOrInFlightHardStop(upTo: currentBarrier)
        let barrierChangedSinceStart = !isStopBarrierCurrent(myStopBarrier)
            || hasPendingOrInFlightHardStop(upTo: myStopBarrier)
        let effectiveStopBarrier: StopBarrierSnapshot
        if barrierChangedSinceStart {
            let executionConfigChanged: Bool
            if let activeResolution = outcome.activeSelectionResolution {
                let newActiveKeyRevision = Self.activeEndpointKeyRevision(
                    for: activeResolution.selection,
                    in: activeResolution.endpointActiveOriginKeyRevisions
                )
                let resolvedEffectiveReadiness = liveEffectiveReadiness(
                    for: activeResolution,
                    backendObservationAccepted: backendObservationAccepted
                )
                executionConfigChanged = Self.didActiveExecutionConfigChange(
                    previousSelection: preCommitSelection,
                    previousBackend: outgoingBackendBeforeCommit,
                    previousActiveEndpoint: preCommitActiveEndpoint,
                    previousActiveKeyRevision: preCommitActiveKeyRevision,
                    previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                    newResolution: activeResolution,
                    newActiveKeyRevision: newActiveKeyRevision,
                    effectiveLocalities: ollamaLocalityStatuses,
                    resolvedEffectiveReadiness: resolvedEffectiveReadiness,
                    hasLiveUnacknowledgedBackendIndependentExternalLocality: activeUnacknowledgedBackendIndependentExternalOllamaLocality() != nil
                ).didChangeExecutionConfig
            } else {
                executionConfigChanged = activeLocalityChanged && activeUnacknowledgedExternalOllamaLocality() != nil
            }
            if !activeStopOrHardStopPending
                && (state == .thinking || state == .acting)
                && executionConfigChanged {
                effectiveStopBarrier = currentBarrier
            } else {
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: preAckState,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
                if activeLocalityChanged || outcome.activeSelectionResolution != nil {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                }
                await syncCaptureSamplingMode()
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: preAckState,
                        initialExpectedTurnGeneration: expectedTurnGenerationAfterPreCutoff,
                        initialExpectedStateTransitionGeneration: expectedStateTransitionGenerationAfterPreCutoff
                    )
                    return
                }
                if modelSwitchSequence == committedModelSwitchSequence,
                   adoptedControllerStateVersion == outcome.controllerStateVersion {
                    publishProjection()
                }
                return
            }
        } else {
            effectiveStopBarrier = myStopBarrier
        }

        var reconcileBaseline = (
            state: preAckState,
            turnGen: expectedTurnGenerationAfterPreCutoff,
            stateGen: expectedStateTransitionGenerationAfterPreCutoff
        )
        var didSyncActiveBackendLocality = false
        if let activeResolution = outcome.activeSelectionResolution {
            let preApplyStateGen = stateTransitionGeneration
            let handledEarly = await applyPostCommitActiveResolutionTransition(
                activeResolution: activeResolution,
                backendObservationAccepted: backendObservationAccepted,
                expectedModelSwitchSequence: committedModelSwitchSequence,
                committedControllerStateVersion: outcome.controllerStateVersion,
                stopBarrier: effectiveStopBarrier,
                preOpState: preAckState,
                outgoingBackend: outgoingBackendBeforeCommit,
                previousSelection: preCommitSelection,
                previousActiveEndpoint: preCommitActiveEndpoint,
                previousActiveKeyRevision: preCommitActiveKeyRevision,
                previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                barrierChangedSinceStart: barrierChangedSinceStart,
                didCutOffActiveTurn: false,
                expectedTurnGenerationAfterPreCutoff: expectedTurnGenerationAfterPreCutoff,
                expectedStateTransitionGenerationAfterPreCutoff: expectedStateTransitionGenerationAfterPreCutoff
            )
            if !handledEarly && stateTransitionGeneration != preApplyStateGen {
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            }
            if handledEarly {
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
        } else if activeLocalityChanged && activeUnacknowledgedExternalOllamaLocality() != nil {
            let preApplyStateGen = stateTransitionGeneration
            let cutoffModelSwitchSeq = committedModelSwitchSequence
            let cutoffAdoptedVersion = outcome.controllerStateVersion
            let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                stopBarrier: effectiveStopBarrier,
                canTransitionNonActiveState: !state.isPaused && state != .stopped,
                stillCurrent: {
                    self.modelSwitchSequence == cutoffModelSwitchSeq
                        && self.adoptedControllerStateVersion == cutoffAdoptedVersion
                }
            )
            if !handledEarly && stateTransitionGeneration != preApplyStateGen {
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            }
            await syncActiveBackendOllamaLocalityIfNeeded()
            didSyncActiveBackendLocality = true
            if handledEarly {
                if modelSwitchSequence == committedModelSwitchSequence,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSequence,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
        } else if activeLocalityChanged && activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil {
            latestUnacknowledgedRouteUnderlyingReadiness = nil
        }

        let writtenStateGen = stateTransitionGeneration
        if !didSyncActiveBackendLocality && (activeLocalityChanged || outcome.activeSelectionResolution != nil) {
            await syncActiveBackendOllamaLocalityIfNeeded()
        }
        await syncCaptureSamplingMode()
        if modelSwitchSequence == committedModelSwitchSequence,
           adoptedControllerStateVersion == outcome.controllerStateVersion,
           isStopBarrierCurrent(effectiveStopBarrier),
           !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier),
           stateTransitionGeneration == writtenStateGen {
            publishProjection()
        }
        if modelSwitchSequence == committedModelSwitchSequence,
           await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
            await reconcileLateCommittedControllerState(
                stopBarrier: myStopBarrier,
                expectedModelSwitchSequence: committedModelSwitchSequence,
                initialPreOpState: reconcileBaseline.state,
                initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
            )
        }
    }

    private func reconcileBehindControllerOnPreCommitAbort(
        switchGeneration: UInt64,
        stopBarrier myStopBarrier: StopBarrierSnapshot,
        initialPreOpState: SessionState? = nil,
        initialExpectedTurnGeneration: UInt64? = nil,
        initialExpectedStateTransitionGeneration: UInt64? = nil
    ) async {
        guard switchGeneration == modelSwitchSequence else {
            return
        }
        if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
            await reconcileLateCommittedControllerState(
                stopBarrier: myStopBarrier,
                expectedModelSwitchSequence: switchGeneration,
                initialPreOpState: initialPreOpState,
                initialExpectedTurnGeneration: initialExpectedTurnGeneration,
                initialExpectedStateTransitionGeneration: initialExpectedStateTransitionGeneration
            )
        }
    }

    /// Reconciles late-committed controller state without bumping `modelSwitchSequence`,
    /// so any concurrent primary model-switch/upsert/ack operation is not falsely cancelled.
    private func reconcileLateCommittedControllerState(
        stopBarrier myStopBarrier: StopBarrierSnapshot,
        expectedModelSwitchSequence: UInt64? = nil,
        initialPreOpState: SessionState? = nil,
        initialExpectedTurnGeneration: UInt64? = nil,
        initialExpectedStateTransitionGeneration: UInt64? = nil
    ) async {
        var currentBaseline: (state: SessionState, turnGeneration: UInt64, stateTransitionGeneration: UInt64)
        if let initialPreOpState, let initialExpectedTurnGeneration, let initialExpectedStateTransitionGeneration {
            currentBaseline = (initialPreOpState, initialExpectedTurnGeneration, initialExpectedStateTransitionGeneration)
        } else {
            currentBaseline = (state, turnGeneration, stateTransitionGeneration)
        }
        while await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
            if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                return
            }
            if let hook = onAfterReconcileEntryVersionCheckForTesting {
                onAfterReconcileEntryVersionCheckForTesting = nil
                await hook()
            }
            if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                return
            }
            let entryState = currentBaseline.state
            let entryTurnGeneration = currentBaseline.turnGeneration
            let entryStateTransitionGeneration = currentBaseline.stateTransitionGeneration
            let entryAdoptedVersion = adoptedControllerStateVersion
            let entryAdoptedState = currentCoordinatorAdoptedModelState()
            let sync = await modelSwitchController.resolveCurrentModelStateSnapshot(
                activeCustomRuleCount: activeCustomRules.count,
                readinessController: readinessController,
                coordinatorAdoptedState: entryAdoptedState
            )
            if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                return
            }
            if sync.controllerStateVersion <= adoptedControllerStateVersion {
                continue
            }
            if (adoptedControllerStateVersion != entryAdoptedVersion
                || currentCoordinatorAdoptedModelState() != entryAdoptedState)
                && sync.activeSelectionResolution == nil {
                continue
            }

            let outgoingBackendBeforeCommit = backend
            let preCommitSelection = savedModelSelection
            let preCommitActiveEndpoint = activeAdoptedEndpointConfig
            let preCommitActiveKeyRevision = activeAdoptedEndpointActiveOriginKeyRevision()
            let preCommitEndpoints = endpointConfigurations
            let preCommitKeyRevisions = adoptedEndpointKeyRevisions
            let preCommitDirectInjectedToken = adoptedDirectInjectedBackendToken

            hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints || sync.hasLoadedPersistedEndpoints
            adoptEndpointsConvergenceState(
                hasPending: sync.hasPendingEndpointsConvergence,
                sequence: sync.endpointsConvergenceSequence
            )
            if sync.hasExplicitSelectionMutation || sync.activeSelectionResolution?.hasExplicitSelectionMutation == true {
                hasAdoptedExplicitModelSelectionOrInjection = true
            }
            hasRestoredInitialConfiguration = hasLoadedPersistedEndpoints
                && (sync.hasLoadedPersistedSelection || hasAdoptedExplicitModelSelectionOrInjection)
            adoptedControllerStateVersion = sync.controllerStateVersion
            adoptedSelectionStateVersion = max(
                adoptedSelectionStateVersion,
                sync.activeSelectionResolution?.selectionStateVersion ?? sync.selectionStateVersion
            )
            endpointConfigurations = sync.endpoints
            let previousActiveLocality = activeAdoptedOllamaLocality()
            let localityChanged = mergeOllamaLocalities(
                sync.ollamaLocalityStatuses,
                for: sync.endpoints,
                observationSequences: sync.ollamaLocalityObservationSequences,
                previousEndpoints: preCommitEndpoints
            ).didChange
            let activeLocalityChanged = (previousActiveLocality != activeAdoptedOllamaLocality())
            adoptKeychainPersistenceMode(
                sync.keychainPersistenceMode,
                observationSequence: sync.keychainModeObservationSequence
            )
            adoptedEndpointKeyRevisions = sync.endpointKeyRevisions
            adoptedEndpointActiveOriginKeyRevisions = sync.endpointActiveOriginKeyRevisions
            invalidateConnectionProbesForEndpointDiffs(
                previousEndpoints: preCommitEndpoints,
                newEndpoints: sync.endpoints,
                previousKeyRevisions: preCommitKeyRevisions,
                newKeyRevisions: sync.endpointKeyRevisions
            )
            var backendObservationAccepted = true
            if let activeResolution = sync.activeSelectionResolution {
                adoptedDirectInjectedBackendToken = activeResolution.directInjectedBackendToken
                isFirstLaunchModelDefault = activeResolution.isFirstLaunchDefault
                savedModelSelection = activeResolution.selection
                for bumpedID in vertexSelectionRegistry.commitSelection(activeResolution.selection) {
                    connectionProbeSequenceByEndpointID[bumpedID, default: 0] &+= 1
                }
                backend = activeResolution.backend
                activeBackendOllamaRoute = (activeResolution.backend is any OllamaLocalitySynchronizing) ? .some(activeResolution.backendOllamaRoute) : nil
                let backendAdoption = adoptBackendIndependentExternalOllamaReport(
                    from: activeResolution,
                    selection: activeResolution.selection,
                    endpoints: activeResolution.endpoints,
                    didReplaceBackend: Self.backendsDiffer(outgoingBackendBeforeCommit, activeResolution.backend)
                )
                backendObservationAccepted = backendAdoption.accepted
                let baseBadge = syncingBadgeWithLiveCustomInstructionCount(
                    activeResolution.rawProvenanceBadge ?? activeResolution.provenanceBadge
                )
                rawProvenanceBadge = baseBadge
                var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
                    baseBadge,
                    selection: activeResolution.selection,
                    endpoints: activeResolution.endpoints,
                    imageAttached: false
                )
                if activeResolution.isOllamaRouteMismatch,
                   case .requiresExternalRouteAcknowledgement(let gateLocality) = activeResolution.effectiveReadiness {
                    updatedBadge = Self.applyingExternalRouteWarning(updatedBadge, locality: gateLocality)
                }
                provenanceBadge = updatedBadge
                activeAdoptedEndpointConfig = Self.matchingEndpoint(
                    for: activeResolution.selection,
                    in: activeResolution.endpoints
                )
            } else {
                activeAdoptedEndpointConfig = Self.matchingEndpoint(
                    for: savedModelSelection,
                    in: sync.endpoints
                )
                if localityChanged && activeLocalityChanged {
                    rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
                    provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                        rawProvenanceBadge,
                        selection: savedModelSelection,
                        endpoints: sync.endpoints,
                        imageAttached: false
                    )
                }
            }
            modelConfigRevision &+= 1
            readinessRefreshGeneration &+= 1
            invalidatePendingVoiceActivationIfDisallowedByCurrentState()

            let currentBarrier = currentStopBarrier()
            let activeStopOrHardStopPending = hasPendingOrInFlightHardStop(upTo: currentBarrier)
            let barrierChangedSinceStart = !isStopBarrierCurrent(myStopBarrier)
                || hasPendingOrInFlightHardStop(upTo: myStopBarrier)
            let effectiveStopBarrier: StopBarrierSnapshot
            if barrierChangedSinceStart {
                let executionConfigChanged: Bool
                if let activeResolution = sync.activeSelectionResolution {
                    let newActiveKeyRevision = Self.activeEndpointKeyRevision(
                        for: activeResolution.selection,
                        in: activeResolution.endpointActiveOriginKeyRevisions
                    )
                    let resolvedEffectiveReadiness = liveEffectiveReadiness(
                        for: activeResolution,
                        backendObservationAccepted: backendObservationAccepted
                    )
                    executionConfigChanged = Self.didActiveExecutionConfigChange(
                        previousSelection: preCommitSelection,
                        previousBackend: outgoingBackendBeforeCommit,
                        previousActiveEndpoint: preCommitActiveEndpoint,
                        previousActiveKeyRevision: preCommitActiveKeyRevision,
                        previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                        newResolution: activeResolution,
                        newActiveKeyRevision: newActiveKeyRevision,
                        effectiveLocalities: ollamaLocalityStatuses,
                        resolvedEffectiveReadiness: resolvedEffectiveReadiness,
                        hasLiveUnacknowledgedBackendIndependentExternalLocality: activeUnacknowledgedBackendIndependentExternalOllamaLocality() != nil
                    ).didChangeExecutionConfig
                } else {
                    executionConfigChanged = activeLocalityChanged && activeUnacknowledgedExternalOllamaLocality() != nil
                }
                if !activeStopOrHardStopPending
                    && (state == .thinking || state == .acting)
                    && executionConfigChanged {
                    effectiveStopBarrier = currentBarrier
                } else {
                    if activeLocalityChanged || sync.activeSelectionResolution != nil {
                        await syncActiveBackendOllamaLocalityIfNeeded()
                    }
                    await syncCaptureSamplingMode()
                    if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                        return
                    }
                    if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        continue
                    }
                    if let hook = onAfterReconcileBarrierVersionCheckForTesting {
                        onAfterReconcileBarrierVersionCheckForTesting = nil
                        await hook()
                    }
                    if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                        return
                    }
                    if adoptedControllerStateVersion == sync.controllerStateVersion {
                        publishProjection()
                    }
                    return
                }
            } else {
                effectiveStopBarrier = myStopBarrier
            }

            var didSyncActiveBackendLocality = false
            if let activeResolution = sync.activeSelectionResolution {
                let preApplyStateGen = stateTransitionGeneration
                let handledEarly = await applyPostCommitActiveResolutionTransition(
                    activeResolution: activeResolution,
                    backendObservationAccepted: backendObservationAccepted,
                    expectedModelSwitchSequence: expectedModelSwitchSequence,
                    committedControllerStateVersion: sync.controllerStateVersion,
                    stopBarrier: effectiveStopBarrier,
                    preOpState: entryState,
                    outgoingBackend: outgoingBackendBeforeCommit,
                    previousSelection: preCommitSelection,
                    previousActiveEndpoint: preCommitActiveEndpoint,
                    previousActiveKeyRevision: preCommitActiveKeyRevision,
                    previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                    barrierChangedSinceStart: barrierChangedSinceStart,
                    didCutOffActiveTurn: false,
                    expectedTurnGenerationAfterPreCutoff: entryTurnGeneration,
                    expectedStateTransitionGenerationAfterPreCutoff: entryStateTransitionGeneration
                )
                if !handledEarly && stateTransitionGeneration != preApplyStateGen {
                    currentBaseline = (state, turnGeneration, stateTransitionGeneration)
                }
                if handledEarly {
                    if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                        return
                    }
                    if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        continue
                    }
                    return
                }
            } else if activeLocalityChanged && activeUnacknowledgedExternalOllamaLocality() != nil {
                let preApplyStateGen = stateTransitionGeneration
                let cutoffAdoptedVersion = sync.controllerStateVersion
                let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                    stopBarrier: effectiveStopBarrier,
                    canTransitionNonActiveState: !state.isPaused && state != .stopped,
                    stillCurrent: {
                        if let expectedModelSwitchSequence, self.modelSwitchSequence != expectedModelSwitchSequence {
                            return false
                        }
                        return self.adoptedControllerStateVersion == cutoffAdoptedVersion
                    }
                )
                if !handledEarly && stateTransitionGeneration != preApplyStateGen {
                    currentBaseline = (state, turnGeneration, stateTransitionGeneration)
                }
                await syncActiveBackendOllamaLocalityIfNeeded()
                didSyncActiveBackendLocality = true
                if handledEarly {
                    if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                        return
                    }
                    if await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        continue
                    }
                    return
                }
            } else if activeLocalityChanged && activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil {
                latestUnacknowledgedRouteUnderlyingReadiness = nil
            }

            let writtenStateGen = stateTransitionGeneration
            if !didSyncActiveBackendLocality && (activeLocalityChanged || sync.activeSelectionResolution != nil) {
                await syncActiveBackendOllamaLocalityIfNeeded()
            }
            await syncCaptureSamplingMode()
            if let expectedModelSwitchSequence, modelSwitchSequence != expectedModelSwitchSequence {
                return
            }
            if isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && adoptedControllerStateVersion == sync.controllerStateVersion
                && stateTransitionGeneration == writtenStateGen {
                publishProjection()
            }
        }
    }

    private static func ollamaRouteChanged(
        previous: EndpointConfiguration?,
        current: EndpointConfiguration
    ) -> Bool {
        guard let previous else {
            return true
        }
        return OllamaRouteDescriptor(endpoint: previous) != OllamaRouteDescriptor(endpoint: current)
    }

    private struct OllamaLocalityMergeResult {
        let didChange: Bool
        let acceptedEndpointIDs: Set<UUID>
    }

    @discardableResult
    private func adoptKeychainPersistenceMode(
        _ mode: KeychainPersistenceMode,
        observationSequence: UInt64
    ) -> Bool {
        guard observationSequence >= latestAdoptedKeychainModeSequence else {
            return false
        }
        latestAdoptedKeychainModeSequence = observationSequence
        let changed = (keychainPersistenceMode != mode)
        keychainPersistenceMode = mode
        return changed
    }

    private func shouldFailClosedForUnloadedPersistedConfiguration(
        selection: SavedModelSelection
    ) -> Bool {
        guard hasExplicitProviderWiring else {
            return false
        }
        if !hasRestoredInitialConfiguration && !hasAdoptedExplicitModelSelectionOrInjection {
            return true
        }
        if !hasLoadedPersistedEndpoints, case .configuredEndpoint = selection {
            return true
        }
        return false
    }

    private struct SingleOllamaLocalityMergeResult {
        let didChange: Bool
        let accepted: Bool
        let sequenceAdvanced: Bool
    }

    @discardableResult
    private func mergeSingleOllamaLocality(
        _ status: OllamaLocalityStatus,
        for endpointID: UUID,
        observationSequence: UInt64,
        configChanged: Bool = false
    ) -> SingleOllamaLocalityMergeResult {
        guard endpointConfigurations.first(where: { $0.id == endpointID })?.preset == .ollama else {
            return SingleOllamaLocalityMergeResult(didChange: false, accepted: false, sequenceAdvanced: false)
        }
        let latestAccepted = latestAdoptedOllamaLocalitySequenceByEndpointID[endpointID] ?? 0
        if !configChanged && observationSequence < latestAccepted {
            return SingleOllamaLocalityMergeResult(didChange: false, accepted: false, sequenceAdvanced: false)
        }
        let acceptedSeq = configChanged
            ? max(latestAccepted, readinessController.allocateLocalityObservationSequence())
            : max(latestAccepted, observationSequence)
        let sequenceAdvanced = configChanged || (observationSequence > latestAccepted)
        latestAdoptedOllamaLocalitySequenceByEndpointID[endpointID] = acceptedSeq
        var didChange = false
        if ollamaLocalityStatuses[endpointID] != status {
            ollamaLocalityStatuses[endpointID] = status
            if savedModelSelection == .configuredEndpoint(endpointID: endpointID) {
                activeOllamaLocalityRevision &+= 1
            }
            didChange = true
        }
        return SingleOllamaLocalityMergeResult(
            didChange: didChange,
            accepted: true,
            sequenceAdvanced: sequenceAdvanced
        )
    }

    @discardableResult
    private func mergeOllamaLocalities(
        _ incoming: [UUID: OllamaLocalityStatus],
        for newEndpoints: [EndpointConfiguration],
        observationSequences: [UUID: UInt64],
        previousEndpoints: [EndpointConfiguration],
        excludingEndpointIDs: Set<UUID> = []
    ) -> OllamaLocalityMergeResult {
        let prevByID = Dictionary(uniqueKeysWithValues: previousEndpoints.map { ($0.id, $0) })
        let ollamaEndpoints = newEndpoints.filter { $0.preset == .ollama }
        let ollamaIDs = Set(ollamaEndpoints.map(\.id))
        var didChange = false
        var acceptedEndpointIDs: Set<UUID> = []

        for removedID in Set(ollamaLocalityStatuses.keys).subtracting(ollamaIDs) {
            if excludingEndpointIDs.contains(removedID) {
                continue
            }
            ollamaLocalityStatuses.removeValue(forKey: removedID)
            latestAdoptedOllamaLocalitySequenceByEndpointID[removedID] = readinessController.allocateLocalityObservationSequence()
            if savedModelSelection == .configuredEndpoint(endpointID: removedID) {
                activeOllamaLocalityRevision &+= 1
            }
            didChange = true
        }

        for endpoint in ollamaEndpoints {
            if excludingEndpointIDs.contains(endpoint.id) {
                continue
            }
            let routeChanged = Self.ollamaRouteChanged(previous: prevByID[endpoint.id], current: endpoint)
            let latestAccepted = latestAdoptedOllamaLocalitySequenceByEndpointID[endpoint.id] ?? 0
            let incomingSeq = observationSequences[endpoint.id] ?? 0
            if !routeChanged && incomingSeq < latestAccepted {
                continue
            }
            if let status = incoming[endpoint.id] {
                let acceptedSeq = max(latestAccepted, incomingSeq)
                latestAdoptedOllamaLocalitySequenceByEndpointID[endpoint.id] = acceptedSeq
                acceptedEndpointIDs.insert(endpoint.id)
                if ollamaLocalityStatuses[endpoint.id] != status {
                    ollamaLocalityStatuses[endpoint.id] = status
                    if savedModelSelection == .configuredEndpoint(endpointID: endpoint.id) {
                        activeOllamaLocalityRevision &+= 1
                    }
                    didChange = true
                }
            } else if routeChanged {
                let acceptedSeq = max(latestAccepted, readinessController.allocateLocalityObservationSequence())
                latestAdoptedOllamaLocalitySequenceByEndpointID[endpoint.id] = acceptedSeq
                if ollamaLocalityStatuses.removeValue(forKey: endpoint.id) != nil {
                    if savedModelSelection == .configuredEndpoint(endpointID: endpoint.id) {
                        activeOllamaLocalityRevision &+= 1
                    }
                    didChange = true
                }
            }
        }

        return OllamaLocalityMergeResult(
            didChange: didChange,
            acceptedEndpointIDs: acceptedEndpointIDs
        )
    }

    private func currentOllamaRouteMismatchLocality(
        backendRouteOverride: OllamaRouteDescriptor?? = nil,
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) -> OllamaLocalityStatus? {
        guard case .configuredEndpoint(let endpointID) = selection,
              backend is any OllamaLocalitySynchronizing else {
            return nil
        }
        let observedBackendRoute: OllamaRouteDescriptor?
        if let backendRouteOverride {
            observedBackendRoute = backendRouteOverride
        } else if let cached = activeBackendOllamaRoute {
            observedBackendRoute = cached
        } else {
            return nil
        }
        let configuredEndpoint = endpoints.first(where: { $0.id == endpointID })
        guard configuredEndpoint?.preset == .ollama || observedBackendRoute?.preset == .ollama else {
            return nil
        }
        let expectedRoute = configuredEndpoint.map { OllamaRouteDescriptor(endpoint: $0) }
        if expectedRoute == nil || observedBackendRoute != expectedRoute {
            return .externalUnverifiedRoute(
                reason: "Active backend route does not match configured Ollama endpoint route."
            )
        }
        return nil
    }

    private func syncingBadgeWithLiveCustomInstructionCount(_ badge: ProvenanceBadge) -> ProvenanceBadge {
        let liveCount = activeCustomRules.count
        var synced = badge
        synced.activeCustomRuleCount = liveCount
        if liveCount > 0 {
            if !synced.transmittedModalities.isEmpty || synced.transmitsExternally {
                synced.transmittedModalities.insert(.customInstructions)
            }
        } else {
            synced.transmittedModalities.remove(.customInstructions)
        }
        synced.formattedSentSummary = ProvenanceBadge.formatSentSummary(
            transmitsExternally: synced.transmitsExternally,
            transmittedModalities: synced.transmittedModalities,
            activeCustomRuleCount: liveCount
        )
        return synced
    }

    private func liveBadgeImageAttached(default fallback: Bool = false) -> Bool {
        if fallback {
            return true
        }
        guard state == .thinking || state == .acting,
              let disclosed = activeTurnDisclosedImageAttached,
              disclosed.turnGeneration == turnGeneration,
              disclosed.imageAttached else {
            return false
        }
        return true
    }

    private func enrichProvenanceBadgeWithMergedLocality(
        _ baseBadge: ProvenanceBadge,
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration],
        imageAttached: Bool = false,
        backendRouteOverride: OllamaRouteDescriptor?? = nil
    ) -> ProvenanceBadge {
        var enriched = readinessController.enrichProvenanceBadge(
            baseBadge,
            selection: selection,
            endpoints: endpoints,
            ollamaLocalityStatuses: ollamaLocalityStatuses,
            imageAttached: imageAttached
        )
        if let mismatchLocality = currentOllamaRouteMismatchLocality(
            backendRouteOverride: backendRouteOverride,
            selection: selection,
            endpoints: endpoints
        ) {
            return Self.applyingExternalRouteWarning(enriched, locality: mismatchLocality, imageAttached: imageAttached)
        }
        if let backendExternal = activeBackendIndependentExternalOllamaLocality(
            selection: selection,
            endpoints: endpoints
        ) {
            return Self.applyingExternalRouteWarning(enriched, locality: backendExternal, imageAttached: imageAttached)
        }
        if imageAttached && enriched.transmitsExternally {
            enriched.transmittedModalities.insert(.stillImageROI)
            enriched.formattedSentSummary = ProvenanceBadge.formatSentSummary(
                transmitsExternally: true,
                transmittedModalities: enriched.transmittedModalities,
                activeCustomRuleCount: enriched.activeCustomRuleCount
            )
        }
        return enriched
    }

    private func activeBackendIndependentExternalOllamaLocality() -> OllamaLocalityStatus? {
        activeBackendIndependentExternalOllamaLocality(
            selection: savedModelSelection,
            endpoints: endpointConfigurations
        )
    }

    private func activeBackendIndependentExternalOllamaLocality(
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) -> OllamaLocalityStatus? {
        guard backend is any OllamaLocalitySynchronizing,
              let report = activeBackendIndependentExternalOllamaReport,
              case .configuredEndpoint(let endpointID) = selection,
              endpointID == report.endpointID,
              let endpoint = endpoints.first(where: { $0.id == endpointID }),
              endpoint.preset == .ollama,
              OllamaRouteDescriptor(endpoint: endpoint) == report.route,
              !report.locality.isVerifiedLocal else {
            return nil
        }
        return report.locality
    }

    private func activeUnacknowledgedBackendIndependentExternalOllamaLocality() -> OllamaLocalityStatus? {
        activeUnacknowledgedBackendIndependentExternalOllamaLocality(
            selection: savedModelSelection,
            endpoints: endpointConfigurations
        )
    }

    private func activeUnacknowledgedBackendIndependentExternalOllamaLocality(
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) -> OllamaLocalityStatus? {
        guard case .configuredEndpoint(let endpointID) = selection,
              let endpoint = endpoints.first(where: { $0.id == endpointID }),
              !endpoint.externalRouteAcknowledged else {
            return nil
        }
        return activeBackendIndependentExternalOllamaLocality(
            selection: selection,
            endpoints: endpoints
        )
    }

    @discardableResult
    private func updateActiveBackendIndependentExternalOllamaReport(
        from gate: OllamaRouteGateEvaluation?,
        endpoints: [EndpointConfiguration],
        isSameBackendAndRoute: Bool
    ) -> Bool {
        guard isSameBackendAndRoute else {
            return false
        }
        let previousReport = activeBackendIndependentExternalOllamaReport
        guard backend is any OllamaLocalitySynchronizing,
              case .configuredEndpoint(let activeEndpointID) = savedModelSelection,
              let activeEndpoint = endpoints.first(where: { $0.id == activeEndpointID }),
              activeEndpoint.preset == .ollama else {
            activeBackendIndependentExternalOllamaReport = nil
            return previousReport != nil
        }
        guard let gate,
              gate.endpointID == activeEndpointID,
              !gate.isRouteMismatch,
              let probeSeq = gate.backendReadinessObservationSequence,
              probeSeq >= latestAdoptedBackendReadinessSequence else {
            return false
        }
        latestAdoptedBackendReadinessSequence = probeSeq
        if gate.isBackendIndependentExternalReport && !gate.localityStatus.isVerifiedLocal {
            activeBackendIndependentExternalOllamaReport = BackendIndependentExternalOllamaReport(
                endpointID: activeEndpointID,
                route: OllamaRouteDescriptor(endpoint: activeEndpoint),
                locality: gate.localityStatus
            )
        } else {
            activeBackendIndependentExternalOllamaReport = nil
        }
        return previousReport != activeBackendIndependentExternalOllamaReport
    }

    private struct BackendIndependentReportAdoptionResult: Sendable {
        let didChange: Bool
        let accepted: Bool
    }

    @discardableResult
    private func adoptBackendIndependentExternalOllamaReport(
        from resolution: ModelSwitchResolution,
        selection: SavedModelSelection,
        endpoints: [EndpointConfiguration],
        didReplaceBackend: Bool
    ) -> BackendIndependentReportAdoptionResult {
        let previousReport = activeBackendIndependentExternalOllamaReport
        if didReplaceBackend {
            latestAdoptedBackendReadinessSequence = 0
            activeBackendIndependentExternalOllamaReport = nil
        }
        guard case .configuredEndpoint(let activeEndpointID) = selection,
              let activeEndpoint = endpoints.first(where: { $0.id == activeEndpointID }),
              activeEndpoint.preset == .ollama,
              backend is any OllamaLocalitySynchronizing else {
            activeBackendIndependentExternalOllamaReport = nil
            return BackendIndependentReportAdoptionResult(
                didChange: previousReport != activeBackendIndependentExternalOllamaReport,
                accepted: true
            )
        }
        if !didReplaceBackend && Self.backendsDiffer(backend, resolution.backend) {
            return BackendIndependentReportAdoptionResult(
                didChange: previousReport != activeBackendIndependentExternalOllamaReport,
                accepted: false
            )
        }
        guard resolution.selection == selection,
              !Self.backendsDiffer(backend, resolution.backend),
              resolution.backend is any OllamaLocalitySynchronizing,
              !resolution.isOllamaRouteMismatch,
              resolution.backendOllamaRoute == OllamaRouteDescriptor(endpoint: activeEndpoint),
              let probeSeq = resolution.backendReadinessObservationSequence else {
            return BackendIndependentReportAdoptionResult(
                didChange: previousReport != activeBackendIndependentExternalOllamaReport,
                accepted: didReplaceBackend
            )
        }
        guard probeSeq >= latestAdoptedBackendReadinessSequence else {
            return BackendIndependentReportAdoptionResult(
                didChange: previousReport != activeBackendIndependentExternalOllamaReport,
                accepted: false
            )
        }
        latestAdoptedBackendReadinessSequence = probeSeq
        if let externalLocality = resolution.backendIndependentExternalOllamaLocality,
           !externalLocality.isVerifiedLocal {
            activeBackendIndependentExternalOllamaReport = BackendIndependentExternalOllamaReport(
                endpointID: activeEndpointID,
                route: OllamaRouteDescriptor(endpoint: activeEndpoint),
                locality: externalLocality
            )
        } else {
            activeBackendIndependentExternalOllamaReport = nil
        }
        return BackendIndependentReportAdoptionResult(
            didChange: previousReport != activeBackendIndependentExternalOllamaReport,
            accepted: true
        )
    }

    private static func applyingExternalRouteWarning(
        _ badge: ProvenanceBadge,
        locality: OllamaLocalityStatus,
        imageAttached: Bool = false
    ) -> ProvenanceBadge {
        var updated = badge
        updated.transmitsExternally = true
        if updated.externalHopWarning == nil {
            updated.externalHopWarning = locality.badgeLabel
        }
        if updated.transmittedModalities.isEmpty {
            var modalities: Set<TransmittedModality> = [
                .systemPrompt,
                .userTranscript,
                .axOcrCandidates
            ]
            if updated.activeCustomRuleCount > 0 {
                modalities.insert(.customInstructions)
            }
            if imageAttached {
                modalities.insert(.stillImageROI)
            }
            updated.transmittedModalities = modalities
        } else if imageAttached {
            updated.transmittedModalities.insert(.stillImageROI)
        }
        if updated.payerLabel == "Local Hardware" {
            updated.payerLabel = "User API Key"
        }
        updated.formattedSentSummary = ProvenanceBadge.formatSentSummary(
            transmitsExternally: true,
            transmittedModalities: updated.transmittedModalities,
            activeCustomRuleCount: updated.activeCustomRuleCount
        )
        return updated
    }

    private func activeUnacknowledgedExternalOllamaLocality() -> OllamaLocalityStatus? {
        guard case .configuredEndpoint(let endpointID) = savedModelSelection,
              let endpoint = endpointConfigurations.first(where: { $0.id == endpointID }),
              endpoint.preset == .ollama,
              !endpoint.externalRouteAcknowledged,
              let locality = ollamaLocalityStatuses[endpointID],
              !locality.isVerifiedLocal else {
            return nil
        }
        return locality
    }

    private func isExternalOllamaGateSupersededByNewerLocalOrAcknowledgement(
        _ gate: OllamaRouteGateEvaluation?
    ) -> Bool {
        guard let gate,
              !gate.isRouteMismatch,
              activeUnacknowledgedExternalOllamaLocality() == nil,
              activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil else {
            return false
        }
        if endpointConfigurations.first(where: { $0.id == gate.endpointID })?.externalRouteAcknowledged == true {
            return true
        }
        if gate.isBackendIndependentExternalReport {
            guard let probeSeq = gate.backendReadinessObservationSequence else {
                return false
            }
            return latestAdoptedBackendReadinessSequence > probeSeq
        }
        guard let obsSeq = gate.localityObservationSequence else {
            return false
        }
        return (latestAdoptedOllamaLocalitySequenceByEndpointID[gate.endpointID] ?? 0) > obsSeq
    }

    private func effectiveReadinessWithLiveExternalOllamaGate(
        _ readiness: BackendReadiness,
        underlyingDiagnostic: BackendReadiness? = nil,
        updateUnderlyingDiagnostic: Bool = true,
        isStructuralRouteMismatch: Bool = false
    ) -> BackendReadiness {
        if let extLocality = activeUnacknowledgedExternalOllamaLocality()
            ?? activeUnacknowledgedBackendIndependentExternalOllamaLocality() {
            if updateUnderlyingDiagnostic {
                if let underlyingDiagnostic {
                    latestUnacknowledgedRouteUnderlyingReadiness = underlyingDiagnostic
                } else if case .ready = readiness {
                    latestUnacknowledgedRouteUnderlyingReadiness = nil
                } else if case .requiresExternalRouteAcknowledgement = readiness {
                    latestUnacknowledgedRouteUnderlyingReadiness = nil
                } else {
                    latestUnacknowledgedRouteUnderlyingReadiness = readiness
                }
            }
            return .requiresExternalRouteAcknowledgement(extLocality)
        }
        latestUnacknowledgedRouteUnderlyingReadiness = nil
        if case .requiresExternalRouteAcknowledgement = readiness,
           !isStructuralRouteMismatch,
           let underlyingDiagnostic {
            return underlyingDiagnostic
        }
        return readiness
    }

    private func liveEffectiveReadiness(
        for resolution: ModelSwitchResolution,
        backendObservationAccepted: Bool
    ) -> BackendReadiness {
        var baseReadiness = resolution.effectiveReadiness
        if case .requiresExternalRouteAcknowledgement = baseReadiness,
           !resolution.isOllamaRouteMismatch,
           activeUnacknowledgedExternalOllamaLocality() == nil,
           activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil {
            let supersededBackendIndependentReport = (resolution.backendIndependentExternalOllamaLocality != nil)
                && !backendObservationAccepted
            let supersededClassifierLocality: Bool = {
                guard resolution.backendIndependentExternalOllamaLocality == nil,
                      case .configuredEndpoint(let epID) = resolution.selection,
                      let resSeq = resolution.ollamaLocalityObservationSequences[epID],
                      let latestSeq = latestAdoptedOllamaLocalitySequenceByEndpointID[epID] else {
                    return false
                }
                return latestSeq > resSeq
            }()
            if supersededBackendIndependentReport || supersededClassifierLocality {
                baseReadiness = resolution.underlyingUnacknowledgedRouteReadiness ?? .ready
            }
        }
        return effectiveReadinessWithLiveExternalOllamaGate(
            baseReadiness,
            underlyingDiagnostic: resolution.underlyingUnacknowledgedRouteReadiness,
            isStructuralRouteMismatch: resolution.isOllamaRouteMismatch
        )
    }

    private func applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
        stopBarrier myStopBarrier: StopBarrierSnapshot?,
        canTransitionNonActiveState: Bool,
        forceGateLocality: OllamaLocalityStatus? = nil,
        stillCurrent: @escaping () -> Bool
    ) async -> Bool {
        guard (forceGateLocality ?? activeUnacknowledgedExternalOllamaLocality()) != nil else {
            return false
        }
        let currentBarrier = currentStopBarrier()
        let activeStopOrHardStopPending = hasPendingOrInFlightHardStop(upTo: currentBarrier)
        let effectiveStopBarrier: StopBarrierSnapshot
        if let myStopBarrier {
            let barrierChanged = !isStopBarrierCurrent(myStopBarrier)
                || hasPendingOrInFlightHardStop(upTo: myStopBarrier)
            if barrierChanged {
                guard !activeStopOrHardStopPending && (state == .thinking || state == .acting) else {
                    return false
                }
                effectiveStopBarrier = currentBarrier
            } else {
                effectiveStopBarrier = myStopBarrier
            }
        } else {
            guard !activeStopOrHardStopPending else {
                return false
            }
            effectiveStopBarrier = currentBarrier
        }

        if state == .thinking || state == .acting {
            let outgoingBackend = backend
            let lateDetachedVoiceSession = beginVoiceSessionTeardownSynchronously()
            let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
            lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
            advancePastContiguousReceivedIgnoredLegacyEpochs()
            lastObservedAbortEvent = abortEvent
            abortController.setActingState(false)
            turnGeneration &+= 1
            planRevision &+= 1
            let cancelTask = spawnBackendCancellation(for: outgoingBackend)
            let cutoffTurnGen = turnGeneration
            let lateHadComposerHold = composerTypingState.holdsMotor
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            discardAllUnfinalizedAssistantPreviews()
            state = .paused(.modelChanged)
            let cutoffStateGen = stateTransitionGeneration
            requiresFreshObservationOnResume = true
            let cutoffPlaybackID = activeTTSPlaybackID
            cancelLocalTTSStateSynchronously()
            let cutoffTTSGen = ttsPlaybackGeneration
            invalidatePendingVoiceActivationIfDisallowedByCurrentState()
            retireCurrentSpeechSession()
            if lateHadComposerHold {
                await motorExecutor.setComposerMotorHold(false)
                guard isStopBarrierCurrent(effectiveStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                    && stillCurrent() else {
                    await completeVoiceSessionTeardown(lateDetachedVoiceSession)
                    return true
                }
            }
            if turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen {
                await clearSpeculativePreviewIfNeeded()
            }
            await completeVoiceSessionTeardown(lateDetachedVoiceSession)
            guard isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && stillCurrent() else {
                return true
            }
            await stopTTSIfStillMatching(
                expectedTurnGeneration: cutoffTurnGen,
                expectedTTSGeneration: cutoffTTSGen,
                expectedPlaybackID: cutoffPlaybackID
            )
            guard isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && stillCurrent() else {
                return true
            }
            await cancelTask.value
            guard isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && stillCurrent() else {
                return true
            }
            guard turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen else {
                let postTeardownStateGen = stateTransitionGeneration
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(effectiveStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                    && stillCurrent()
                    && stateTransitionGeneration == postTeardownStateGen else {
                    return true
                }
                publishProjection()
                return true
            }
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(effectiveStopBarrier)
                && !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier)
                && stillCurrent()
                && stateTransitionGeneration == writtenStateGen else {
                return true
            }
            publishProjection()
            return true
        } else if canTransitionNonActiveState && state != .stopped {
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            invalidatePendingVoiceActivationIfDisallowedByCurrentState()
        }
        return false
    }

    private func adoptEndpointsConvergenceState(hasPending: Bool, sequence: UInt64) {
        if sequence > adoptedEndpointsConvergenceSequence {
            adoptedEndpointsConvergenceSequence = sequence
            hasPendingEndpointsConvergence = hasPending
        } else if sequence == adoptedEndpointsConvergenceSequence && hasPending {
            hasPendingEndpointsConvergence = true
        }
    }

    private func adoptSameVersionMetadataAndLocalityIfNeeded(
        outcomeKeychainMode: KeychainPersistenceMode,
        outcomeLocalities: [UUID: OllamaLocalityStatus],
        outcomeLocalitySequences: [UUID: UInt64],
        outcomeHasLoadedPersistedEndpoints: Bool,
        outcomeHasPendingEndpointsConvergence: Bool,
        outcomeEndpointsConvergenceSequence: UInt64,
        activeResolution: ModelSwitchResolution?,
        committedVersion: UInt64,
        keychainModeObservationSequence: UInt64,
        myStopBarrier: StopBarrierSnapshot,
        expectedCustomInstructionRevision: UInt64? = nil,
        expectedCustomRuleDisclosedGeneration: UInt64? = nil,
        expectedActiveCustomRuleCount: Int? = nil
    ) async {
        adoptEndpointsConvergenceState(
            hasPending: outcomeHasPendingEndpointsConvergence,
            sequence: outcomeEndpointsConvergenceSequence
        )
        if outcomeHasLoadedPersistedEndpoints {
            hasLoadedPersistedEndpoints = true
            if activeResolution?.hasExplicitSelectionMutation == true {
                hasAdoptedExplicitModelSelectionOrInjection = true
            }
            if activeResolution?.hasLoadedPersistedSelection == true || hasAdoptedExplicitModelSelectionOrInjection {
                hasRestoredInitialConfiguration = true
            }
        }
        let keychainModeChanged = adoptKeychainPersistenceMode(
            outcomeKeychainMode,
            observationSequence: keychainModeObservationSequence
        )
        let activeEndpointID: UUID? = {
            if case .configuredEndpoint(let id) = savedModelSelection {
                return id
            }
            return nil
        }()
        let previousActiveLocality = activeAdoptedOllamaLocality()
        let mergeResult = mergeOllamaLocalities(
            outcomeLocalities,
            for: endpointConfigurations,
            observationSequences: outcomeLocalitySequences,
            previousEndpoints: endpointConfigurations
        )
        let localityChanged = mergeResult.didChange
        let activeLocalityAccepted = activeEndpointID.map { mergeResult.acceptedEndpointIDs.contains($0) } ?? false
        let activeLocalityChanged = (previousActiveLocality != activeAdoptedOllamaLocality())
        let backendIndependentReportChanged: Bool
        if let activeResolution {
            backendIndependentReportChanged = adoptBackendIndependentExternalOllamaReport(
                from: activeResolution,
                selection: savedModelSelection,
                endpoints: endpointConfigurations,
                didReplaceBackend: false
            ).didChange
        } else {
            backendIndependentReportChanged = false
        }
        if localityChanged || keychainModeChanged || backendIndependentReportChanged {
            readinessRefreshGeneration &+= 1
        }
        if (localityChanged && activeLocalityChanged) || backendIndependentReportChanged {
            let customInstructionsCurrent = (expectedCustomInstructionRevision == nil || expectedCustomInstructionRevision == customInstructionRevision)
                && (expectedCustomRuleDisclosedGeneration == nil || expectedCustomRuleDisclosedGeneration == activeCustomRuleDisclosedGeneration)
                && (expectedActiveCustomRuleCount == nil || expectedActiveCustomRuleCount == activeCustomRules.count)
            if let activeResolution, customInstructionsCurrent {
                rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(
                    activeResolution.rawProvenanceBadge ?? activeResolution.provenanceBadge
                )
            } else {
                rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
            }
            provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                rawProvenanceBadge,
                selection: savedModelSelection,
                endpoints: endpointConfigurations,
                imageAttached: liveBadgeImageAttached()
            )
        }
        let forcedExternalGateLocality = activeUnacknowledgedBackendIndependentExternalOllamaLocality()
        if activeUnacknowledgedExternalOllamaLocality() != nil || forcedExternalGateLocality != nil {
            if activeLocalityAccepted,
               let activeResolution,
               activeResolution.selection == savedModelSelection {
                latestUnacknowledgedRouteUnderlyingReadiness = activeResolution.underlyingUnacknowledgedRouteReadiness
            }
            if (localityChanged && activeLocalityChanged) || backendIndependentReportChanged {
                let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                    stopBarrier: myStopBarrier,
                    canTransitionNonActiveState: !state.isPaused && state != .stopped,
                    forceGateLocality: forcedExternalGateLocality,
                    stillCurrent: { self.adoptedControllerStateVersion == committedVersion }
                )
                await syncActiveBackendOllamaLocalityIfNeeded()
                if handledEarly {
                    return
                }
            } else if activeLocalityAccepted || activeLocalityChanged {
                await syncActiveBackendOllamaLocalityIfNeeded()
            }
        } else {
            if activeLocalityChanged {
                latestUnacknowledgedRouteUnderlyingReadiness = nil
            }
            if activeLocalityAccepted || activeLocalityChanged {
                await syncActiveBackendOllamaLocalityIfNeeded()
            }
        }
        guard keychainModeChanged || localityChanged || backendIndependentReportChanged else {
            return
        }
        if !isStopBarrierCurrent(myStopBarrier) || hasPendingOrInFlightHardStop(upTo: myStopBarrier) {
            if adoptedControllerStateVersion == committedVersion {
                publishProjection()
            }
            return
        }
        let writtenStateGen = stateTransitionGeneration
        await syncCaptureSamplingMode()
        guard adoptedControllerStateVersion == committedVersion,
              isStopBarrierCurrent(myStopBarrier),
              !hasPendingOrInFlightHardStop(upTo: myStopBarrier),
              stateTransitionGeneration == writtenStateGen else {
            return
        }
        publishProjection()
    }

    private func syncActiveBackendOllamaLocalityIfNeeded() async {
        while true {
            guard case .configuredEndpoint(let endpointID) = savedModelSelection,
                  let endpoint = endpointConfigurations.first(where: { $0.id == endpointID }),
                  endpoint.preset == .ollama,
                  let locality = ollamaLocalityStatuses[endpointID],
                  let syncBackend = backend as? any OllamaLocalitySynchronizing else {
                return
            }
            let revBefore = activeOllamaLocalityRevision
            let modelConfigRevBefore = modelConfigRevision
            _ = await syncBackend.synchronizeOllamaLocalityStatus(
                locality,
                expectedRoute: OllamaRouteDescriptor(endpoint: endpoint),
                observationSequence: latestAdoptedOllamaLocalitySequenceByEndpointID[endpointID] ?? 0
            )
            if activeOllamaLocalityRevision == revBefore && modelConfigRevision == modelConfigRevBefore {
                return
            }
        }
    }

    private func activeAdoptedOllamaLocality() -> OllamaLocalityStatus? {
        guard case .configuredEndpoint(let endpointID) = savedModelSelection else {
            return nil
        }
        return ollamaLocalityStatuses[endpointID]
    }

    private func currentCoordinatorAdoptedModelState() -> CoordinatorAdoptedModelState {
        CoordinatorAdoptedModelState(
            selection: savedModelSelection,
            activeEndpoint: activeAdoptedEndpointConfig,
            activeEndpointKeyRevision: activeAdoptedEndpointActiveOriginKeyRevision(),
            isFirstLaunchDefault: isFirstLaunchModelDefault,
            directInjectedBackendToken: adoptedDirectInjectedBackendToken,
            activeOllamaLocality: activeAdoptedOllamaLocality()
        )
    }

    private static func backendsDiffer(_ lhs: any ModelBackend, _ rhs: any ModelBackend) -> Bool {
        if lhs.id != rhs.id {
            return true
        }
        if type(of: lhs) != type(of: rhs) {
            return true
        }
        if type(of: lhs) is AnyClass && type(of: rhs) is AnyClass {
            return ObjectIdentifier(lhs as AnyObject) != ObjectIdentifier(rhs as AnyObject)
        }
        return false
    }

    private func activeAdoptedEndpointActiveOriginKeyRevision() -> UInt64 {
        Self.activeEndpointKeyRevision(for: savedModelSelection, in: adoptedEndpointActiveOriginKeyRevisions)
    }

    private static func activeEndpointKeyRevision(
        for selection: SavedModelSelection,
        in keyRevisions: [UUID: UInt64]
    ) -> UInt64 {
        guard case .configuredEndpoint(let endpointID) = selection else {
            return 0
        }
        return keyRevisions[endpointID, default: 0]
    }

    private static func matchingEndpoint(
        for selection: SavedModelSelection,
        in endpoints: [EndpointConfiguration]
    ) -> EndpointConfiguration? {
        guard case .configuredEndpoint(let endpointID) = selection else {
            return nil
        }
        return endpoints.first(where: { $0.id == endpointID })
    }

    private func invalidateConnectionProbesForEndpointDiffs(
        previousEndpoints: [EndpointConfiguration],
        newEndpoints: [EndpointConfiguration],
        previousKeyRevisions: [UUID: UInt64],
        newKeyRevisions: [UUID: UInt64],
        forceInvalidateEndpointIDs: Set<UUID> = []
    ) {
        let prevByID = Dictionary(uniqueKeysWithValues: previousEndpoints.map { ($0.id, $0) })
        let newByID = Dictionary(uniqueKeysWithValues: newEndpoints.map { ($0.id, $0) })
        var allIDs = Set(prevByID.keys)
        allIDs.formUnion(newByID.keys)
        allIDs.formUnion(previousKeyRevisions.keys)
        allIDs.formUnion(newKeyRevisions.keys)
        allIDs.formUnion(forceInvalidateEndpointIDs)
        for id in allIDs {
            let endpointChanged = (prevByID[id] != newByID[id])
            let keyRevisionChanged = (previousKeyRevisions[id, default: 0] != newKeyRevisions[id, default: 0])
            if endpointChanged || keyRevisionChanged || forceInvalidateEndpointIDs.contains(id) {
                cancelInFlightVertexProbes(for: id)
                latestConnectionProbeResults.removeValue(forKey: id)
                connectionProbeSequenceByEndpointID[id, default: 0] &+= 1
            }
        }
    }

    private static func didActiveExecutionConfigChange(
        previousSelection: SavedModelSelection,
        previousBackend: any ModelBackend,
        previousActiveEndpoint: EndpointConfiguration?,
        previousActiveKeyRevision: UInt64,
        previousDirectInjectedBackendToken: UUID?,
        newResolution: ModelSwitchResolution,
        newActiveKeyRevision: UInt64,
        effectiveLocalities: [UUID: OllamaLocalityStatus],
        resolvedEffectiveReadiness: BackendReadiness,
        hasLiveUnacknowledgedBackendIndependentExternalLocality: Bool = false
    ) -> ActiveExecutionConfigChangeSummary {
        let didChangeSelectionOrBackendID = (newResolution.selection != previousSelection)
            || (newResolution.backend.id != previousBackend.id)
        let didChangeSelectionOrBackend = didChangeSelectionOrBackendID
            || (previousDirectInjectedBackendToken != newResolution.directInjectedBackendToken)
            || Self.backendsDiffer(previousBackend, newResolution.backend)
        let newActiveEndpoint = matchingEndpoint(for: newResolution.selection, in: newResolution.endpoints)
        let modelOrOriginEdited: Bool
        let otherExecutionFieldsEdited: Bool
        let didRevokeExternalAck: Bool
        let endpointPresenceChanged: Bool

        switch (previousActiveEndpoint, newActiveEndpoint) {
        case (let prev?, let next?):
            endpointPresenceChanged = false
            modelOrOriginEdited = (prev.modelIdentifier != next.modelIdentifier)
                || (prev.canonicalOrigin != next.canonicalOrigin)
                || (prev.modelSpeedTier != next.modelSpeedTier)
                || (prev.vertexProjectID != next.vertexProjectID)
                || (prev.vertexLocation != next.vertexLocation)
                || (prev.openCodeProviderID != next.openCodeProviderID)
            otherExecutionFieldsEdited = (prev.baseURLString != next.baseURLString)
                || (prev.preset != next.preset)
                || (prev.apiStyle != next.apiStyle)
                || (prev.visionOverride != next.visionOverride)
                || (prev.structuredJSONOverride != next.structuredJSONOverride)
            didRevokeExternalAck = (prev.externalRouteAcknowledged && !next.externalRouteAcknowledged)
        case (nil, nil):
            endpointPresenceChanged = false
            modelOrOriginEdited = false
            otherExecutionFieldsEdited = false
            didRevokeExternalAck = false
        case (_?, nil), (nil, _?):
            endpointPresenceChanged = true
            modelOrOriginEdited = true
            otherExecutionFieldsEdited = false
            didRevokeExternalAck = false
        }

        let newlyRequiresExternalAck: Bool
        if case .requiresExternalRouteAcknowledgement = resolvedEffectiveReadiness {
            newlyRequiresExternalAck = true
        } else if hasLiveUnacknowledgedBackendIndependentExternalLocality {
            newlyRequiresExternalAck = true
        } else if case .configuredEndpoint(let activeID) = newResolution.selection,
                  let next = newActiveEndpoint,
                  next.preset == .ollama,
                  !next.externalRouteAcknowledged,
                  let loc = effectiveLocalities[activeID],
                  !loc.isVerifiedLocal {
            newlyRequiresExternalAck = true
        } else {
            newlyRequiresExternalAck = false
        }
        let activeKeyChanged = (newActiveKeyRevision != previousActiveKeyRevision)
        let didRevokeOrRequireExternalAck = didRevokeExternalAck || newlyRequiresExternalAck
        let didChangeExecutionConfig = didChangeSelectionOrBackend
            || endpointPresenceChanged
            || modelOrOriginEdited
            || otherExecutionFieldsEdited
            || didRevokeOrRequireExternalAck
            || activeKeyChanged

        return ActiveExecutionConfigChangeSummary(
            didChangeSelectionOrBackendID: didChangeSelectionOrBackendID,
            didChangeSelectionOrBackend: didChangeSelectionOrBackend,
            didChangeModelOrOrigin: modelOrOriginEdited,
            didChangeExecutionConfig: didChangeExecutionConfig,
            didRevokeOrRequireExternalAck: didRevokeOrRequireExternalAck
        )
    }

    private func applyPostCommitActiveResolutionTransition(
        activeResolution: ModelSwitchResolution,
        backendObservationAccepted: Bool,
        expectedModelSwitchSequence: UInt64?,
        committedControllerStateVersion: UInt64,
        stopBarrier myStopBarrier: StopBarrierSnapshot,
        preOpState: SessionState,
        outgoingBackend: any ModelBackend,
        previousSelection: SavedModelSelection,
        previousActiveEndpoint: EndpointConfiguration?,
        previousActiveKeyRevision: UInt64,
        previousDirectInjectedBackendToken: UUID?,
        barrierChangedSinceStart: Bool = false,
        didCutOffActiveTurn: Bool,
        expectedTurnGenerationAfterPreCutoff: UInt64,
        expectedStateTransitionGenerationAfterPreCutoff: UInt64,
        overrideNewActiveKeyRevision: UInt64? = nil
    ) async -> Bool {
        let isOperationStillCurrent: () -> Bool = {
            if let expectedModelSwitchSequence, expectedModelSwitchSequence != self.modelSwitchSequence {
                return false
            }
            return self.adoptedControllerStateVersion == committedControllerStateVersion
        }
        let stateUnchangedSincePreCutoff = !barrierChangedSinceStart
            && (turnGeneration == expectedTurnGenerationAfterPreCutoff)
            && (stateTransitionGeneration == expectedStateTransitionGenerationAfterPreCutoff)
        let effectiveReadiness = liveEffectiveReadiness(
            for: activeResolution,
            backendObservationAccepted: backendObservationAccepted
        )
        let newActiveKeyRevision = overrideNewActiveKeyRevision ?? Self.activeEndpointKeyRevision(
            for: activeResolution.selection,
            in: activeResolution.endpointActiveOriginKeyRevisions
        )
        let changeSummary = Self.didActiveExecutionConfigChange(
            previousSelection: previousSelection,
            previousBackend: outgoingBackend,
            previousActiveEndpoint: previousActiveEndpoint,
            previousActiveKeyRevision: previousActiveKeyRevision,
            previousDirectInjectedBackendToken: previousDirectInjectedBackendToken,
            newResolution: activeResolution,
            newActiveKeyRevision: newActiveKeyRevision,
            effectiveLocalities: ollamaLocalityStatuses,
            resolvedEffectiveReadiness: effectiveReadiness,
            hasLiveUnacknowledgedBackendIndependentExternalLocality: activeUnacknowledgedBackendIndependentExternalOllamaLocality() != nil
        )

        if state == .thinking || state == .acting {
            if changeSummary.didChangeExecutionConfig {
                let lateDetachedVoiceSession = beginVoiceSessionTeardownSynchronously()
                let abortEvent = abortController.triggerExplicitStop(branch: .modelSwitch)
                lastHandledAbortEpoch = max(lastHandledAbortEpoch, abortEvent.newEpoch)
                advancePastContiguousReceivedIgnoredLegacyEpochs()
                lastObservedAbortEvent = abortEvent
                abortController.setActingState(false)
                turnGeneration &+= 1
                planRevision &+= 1
                let cancelTask = spawnBackendCancellation(for: outgoingBackend)
                let cutoffTurnGen = turnGeneration
                let lateHadComposerHold = composerTypingState.holdsMotor
                composerTypingState = .inactive
                resumeAllComposerHoldWaiters()
                discardAllUnfinalizedAssistantPreviews()
                state = .paused(.modelChanged)
                let cutoffStateGen = stateTransitionGeneration
                requiresFreshObservationOnResume = true
                let cutoffPlaybackID = activeTTSPlaybackID
                cancelLocalTTSStateSynchronously()
                let cutoffTTSGen = ttsPlaybackGeneration
                retireCurrentSpeechSession()
                if lateHadComposerHold {
                    await motorExecutor.setComposerMotorHold(false)
                    guard isStopBarrierCurrent(myStopBarrier)
                        && !hasPendingOrInFlightHardStop(upTo: myStopBarrier)
                        && isOperationStillCurrent() else {
                        await completeVoiceSessionTeardown(lateDetachedVoiceSession)
                        return true
                    }
                }
                if turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen {
                    await clearSpeculativePreviewIfNeeded()
                }
                await completeVoiceSessionTeardown(lateDetachedVoiceSession)
                guard isStopBarrierCurrent(myStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: myStopBarrier)
                    && isOperationStillCurrent() else {
                    return true
                }
                await stopTTSIfStillMatching(
                    expectedTurnGeneration: cutoffTurnGen,
                    expectedTTSGeneration: cutoffTTSGen,
                    expectedPlaybackID: cutoffPlaybackID
                )
                guard isStopBarrierCurrent(myStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: myStopBarrier)
                    && isOperationStillCurrent() else {
                    return true
                }
                await cancelTask.value
                guard isStopBarrierCurrent(myStopBarrier)
                    && !hasPendingOrInFlightHardStop(upTo: myStopBarrier)
                    && isOperationStillCurrent() else {
                    return true
                }
                guard turnGeneration == cutoffTurnGen && stateTransitionGeneration == cutoffStateGen else {
                    let postTeardownStateGen = stateTransitionGeneration
                    await syncCaptureSamplingMode()
                    guard isStopBarrierCurrent(myStopBarrier)
                        && !hasPendingOrInFlightHardStop(upTo: myStopBarrier)
                        && isOperationStillCurrent()
                        && stateTransitionGeneration == postTeardownStateGen else {
                        return true
                    }
                    publishProjection()
                    return true
                }
            }
        } else if stateUnchangedSincePreCutoff {
            let directInjectionChanged = (activeResolution.directInjectedBackendToken != previousDirectInjectedBackendToken)
                && changeSummary.didChangeSelectionOrBackend
            if didCutOffActiveTurn || (preOpState.isPaused && (changeSummary.didChangeModelOrOrigin || directInjectionChanged)) {
                state = .paused(.modelChanged)
                requiresFreshObservationOnResume = true
            } else if changeSummary.didChangeSelectionOrBackendID {
                let transition = ModelSwitchTransitionDecision.evaluate(
                    previousState: preOpState,
                    previousSelection: previousSelection,
                    previousBackendID: outgoingBackend.id,
                    newSelection: activeResolution.selection,
                    newBackendID: activeResolution.backend.id,
                    newBackendReadiness: effectiveReadiness,
                    restingFallbackState: restingStateForCurrentModality()
                )
                state = transition.nextSessionState
                requiresFreshObservationOnResume = transition.requiresFreshObservationOnResume
            } else if case .requiresExternalRouteAcknowledgement = effectiveReadiness {
                if state != .stopped {
                    state = .paused(.modelChanged)
                    requiresFreshObservationOnResume = true
                }
            }
        } else if state.isPaused || state == .stopped {
            // Preserve newer paused or stopped state untouched while keeping updated endpoint config.
        } else {
            if changeSummary.didChangeSelectionOrBackend,
               let blockingState = SystemReadinessController.sessionState(for: effectiveReadiness) {
                state = blockingState
                requiresFreshObservationOnResume = (blockingState == .paused(.modelChanged))
            } else if case .requiresExternalRouteAcknowledgement = effectiveReadiness {
                if state != .stopped {
                    state = .paused(.modelChanged)
                    requiresFreshObservationOnResume = true
                }
            }
        }

        return false
    }

    public func testConnectionAndCapabilities(
        for endpointID: UUID,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(expectedStopBarrier) else {
            return
        }
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier) else { return }
        let entryTurnGeneration = turnGeneration
        let entryStateTransitionGeneration = stateTransitionGeneration

        guard let config = endpointConfigurations.first(where: { $0.id == endpointID }) else {
            return
        }
        let probedConfig = config
        let isSelectedEndpoint = (savedModelSelection == .configuredEndpoint(endpointID: endpointID))
        connectionProbeSequenceByEndpointID[endpointID, default: 0] &+= 1
        let myProbeSeq = connectionProbeSequenceByEndpointID[endpointID, default: 0]
        if probedConfig.preset == .geminiVertexADC {
            if !isSelectedEndpoint {
                latestConnectionProbeResults[endpointID] = ConnectionProbeResult(
                    endpointID: endpointID,
                    reachable: false,
                    errorDescription: "Select this Gemini / Vertex AI (ADC) endpoint as the active model before probing so Google ADC is never read while unselected."
                )
                publishProjection()
                return
            }
            if !vertexSelectionRegistry.allowsVertexEndpoint(endpointID) {
                return
            }
        }

        let probeLocalityObsSeq = readinessController.allocateLocalityObservationSequence()
        let probeToken = abortController.issueToken(isSessionActing: false)
        let effectiveProbeToken: AbortToken
        let vertexProbeRunID: UUID?
        if probedConfig.preset == .geminiVertexADC {
            let registered = registerVertexProbeAbortToken(for: endpointID, parentToken: probeToken)
            effectiveProbeToken = registered.token
            vertexProbeRunID = registered.runID
        } else {
            effectiveProbeToken = probeToken
            vertexProbeRunID = nil
        }
        defer {
            if let vertexProbeRunID {
                unregisterVertexProbeAbortToken(for: endpointID, runID: vertexProbeRunID)
            }
        }
        let probedEndpointStillMatches: () -> Bool = {
            guard self.connectionProbeSequenceByEndpointID[endpointID] == myProbeSeq,
                  !effectiveProbeToken.isAborted,
                  let currentConfig = self.endpointConfigurations.first(where: { $0.id == endpointID }) else {
                return false
            }
            if probedConfig.preset == .geminiVertexADC,
               (self.savedModelSelection != .configuredEndpoint(endpointID: endpointID)
                || !self.vertexSelectionRegistry.allowsVertexEndpoint(endpointID)) {
                return false
            }
            return currentConfig == probedConfig
        }
        guard isStopBarrierCurrent(myStopBarrier), probedEndpointStillMatches() else {
            return
        }
        let result = await capabilityProber.probe(
            configuration: probedConfig,
            abortToken: effectiveProbeToken,
            allowVertexADCCredentialRead: isSelectedEndpoint
        )
        guard isStopBarrierCurrent(myStopBarrier), probedEndpointStillMatches() else {
            return
        }

        let resolvedLocality: OllamaLocalityStatus?
        let resolvedLocalityObsSeq: UInt64
        if let reportedLocality = result.ollamaLocality {
            resolvedLocality = reportedLocality
            resolvedLocalityObsSeq = probeLocalityObsSeq
        } else if probedConfig.preset == .ollama {
            let classified = await readinessController.classifyOllamaEndpointWithSequence(probedConfig)
            guard isStopBarrierCurrent(myStopBarrier), probedEndpointStillMatches() else {
                return
            }
            resolvedLocality = classified.status
            resolvedLocalityObsSeq = classified.sequence
        } else {
            resolvedLocality = nil
            resolvedLocalityObsSeq = probeLocalityObsSeq
        }

        let rawBadge: ProvenanceBadge?
        let liveBackendRoute: OllamaRouteDescriptor??
        let shouldUpdateActiveBadge = (savedModelSelection == .configuredEndpoint(endpointID: endpointID))
        if shouldUpdateActiveBadge {
            var convergedBadge: ProvenanceBadge? = nil
            var convergedRoute: OllamaRouteDescriptor?? = nil
            // Concurrent custom-instruction edits are finite user actions; loop until revision and active count settle.
            while true {
                let currentBackend = backend
                let preBadgeModelSwitchSeq = modelSwitchSequence
                let preBadgeModelConfigRev = modelConfigRevision
                let preBadgeCustomInstructionRev = customInstructionRevision
                let preBadgeDisclosedGen = activeCustomRuleDisclosedGeneration
                let preBadgeActiveCustomRuleCount = activeCustomRules.count
                let computedBadge = await currentBackend.provenance(
                    activeCustomRuleCount: preBadgeActiveCustomRuleCount,
                    imageAttached: liveBadgeImageAttached()
                )
                let fetchedBackendRoute: OllamaRouteDescriptor??
                if let syncBackend = currentBackend as? any OllamaLocalitySynchronizing {
                    fetchedBackendRoute = .some(await syncBackend.ollamaRouteDescriptor())
                } else {
                    fetchedBackendRoute = nil
                }
                guard isStopBarrierCurrent(myStopBarrier),
                      probedEndpointStillMatches(),
                      savedModelSelection == .configuredEndpoint(endpointID: endpointID),
                      modelSwitchSequence == preBadgeModelSwitchSeq,
                      modelConfigRevision == preBadgeModelConfigRev,
                      !Self.backendsDiffer(currentBackend, backend) else {
                    return
                }
                if customInstructionRevision != preBadgeCustomInstructionRev
                    || activeCustomRuleDisclosedGeneration != preBadgeDisclosedGen
                    || activeCustomRules.count != preBadgeActiveCustomRuleCount {
                    await Task.yield()
                    continue
                }
                convergedBadge = computedBadge
                convergedRoute = fetchedBackendRoute
                break
            }
            rawBadge = convergedBadge
            liveBackendRoute = convergedRoute
        } else {
            rawBadge = nil
            liveBackendRoute = nil
        }

        // Atomic commit after all awaits pass guards (R26-A1 / R5 P2-1).
        guard isStopBarrierCurrent(myStopBarrier), probedEndpointStillMatches() else {
            return
        }
        latestConnectionProbeResults[endpointID] = result
        let isActiveEndpoint = (savedModelSelection == .configuredEndpoint(endpointID: endpointID))
        var didUpdateActiveLocality = false
        var didAdvanceActiveLocalitySequence = false
        if let resolvedLocality {
            let mergeResult = mergeSingleOllamaLocality(
                resolvedLocality,
                for: endpointID,
                observationSequence: resolvedLocalityObsSeq
            )
            didUpdateActiveLocality = mergeResult.didChange && isActiveEndpoint
            didAdvanceActiveLocalitySequence = mergeResult.sequenceAdvanced && isActiveEndpoint
        }
        if var rawBadge,
           isActiveEndpoint {
            if probedConfig.preset == .geminiVertexADC,
               let adc = result.resolvedProvenanceBadge?.vertexADCDisclosure ?? result.vertexADCDisclosure,
               adc.projectID == (probedConfig.vertexProjectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
               adc.location == (probedConfig.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines) {
                rawBadge.vertexADCDisclosure = adc
                rawBadge.payerLabel = adc.billingProjectNotice
            }
            activeBackendOllamaRoute = (backend is any OllamaLocalitySynchronizing) ? liveBackendRoute : nil
            rawProvenanceBadge = rawBadge
            provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                rawBadge,
                selection: savedModelSelection,
                endpoints: endpointConfigurations,
                imageAttached: liveBadgeImageAttached(),
                backendRouteOverride: liveBackendRoute
            )
            let liveMismatchLocality = currentOllamaRouteMismatchLocality(
                backendRouteOverride: liveBackendRoute,
                selection: savedModelSelection,
                endpoints: endpointConfigurations
            )
            let canTransitionToModelChanged =
                (turnGeneration == entryTurnGeneration && stateTransitionGeneration == entryStateTransitionGeneration)
                || (!state.isPaused && state != .stopped && state != .thinking && state != .acting)
            let unackBackendExternal = activeUnacknowledgedBackendIndependentExternalOllamaLocality()
            if activeUnacknowledgedExternalOllamaLocality() != nil || liveMismatchLocality != nil || unackBackendExternal != nil {
                let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                    stopBarrier: myStopBarrier,
                    canTransitionNonActiveState: canTransitionToModelChanged,
                    forceGateLocality: liveMismatchLocality ?? unackBackendExternal,
                    stillCurrent: probedEndpointStillMatches
                )
                await syncActiveBackendOllamaLocalityIfNeeded()
                if handledEarly {
                    return
                }
            } else {
                latestUnacknowledgedRouteUnderlyingReadiness = nil
                if didUpdateActiveLocality || didAdvanceActiveLocalitySequence {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                }
            }
        } else {
            if isActiveEndpoint {
                let liveMismatchLocality = currentOllamaRouteMismatchLocality(
                    backendRouteOverride: liveBackendRoute,
                    selection: savedModelSelection,
                    endpoints: endpointConfigurations
                )
                if activeUnacknowledgedExternalOllamaLocality() == nil
                    && activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil
                    && liveMismatchLocality == nil {
                    latestUnacknowledgedRouteUnderlyingReadiness = nil
                }
            }
            if didUpdateActiveLocality || didAdvanceActiveLocalitySequence {
                await syncActiveBackendOllamaLocalityIfNeeded()
            }
        }

        let writtenStateGen = stateTransitionGeneration
        await syncCaptureSamplingMode()
        guard isStopBarrierCurrent(myStopBarrier),
              !hasPendingOrInFlightHardStop(upTo: myStopBarrier),
              probedEndpointStillMatches(),
              stateTransitionGeneration == writtenStateGen else {
            return
        }
        publishProjection()
    }

    public func setSummonShortcut(
        _ shortcut: KeyboardShortcutSpec,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        summonShortcut = shortcut
        publishProjection()
    }

    public func setInitialInputModalityPreference(
        _ modality: InputModality,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        initialInputModalityPreference = modality
        publishProjection()
    }

    public func setSelectedSpeechLocale(
        _ locale: String,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(
            expectedStopBarrier,
            drainPendingHardStop: expectedStopBarrier != nil
        ) else {
            return
        }
        let trimmed = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        selectedSpeechLocale = trimmed
        speechLocaleSelectionGeneration &+= 1
        let myLocaleSelectionGen = speechLocaleSelectionGeneration
        let activeSpeechAssets = effectiveSpeechAssets
        let entryVoiceGen = voiceActivationGeneration
        var branchActivationGeneration: UInt64?

        if inputModality == .voice {
            // R9-B2: never bump voiceActivationGeneration before awaiting supportedLocales() / installedLocales().
            // Re-evaluate live state after both awaits complete so a .listening -> .thinking transition does not
            // invalidate the active speech input session ID or drop concurrent runtime failures.
            let supported = await activeSpeechAssets.supportedLocales()
            guard speechLocaleSelectionGeneration == myLocaleSelectionGen else { return }
            supportedSpeechLocales = supported

            let installed = await activeSpeechAssets.installedLocales()
            guard speechLocaleSelectionGeneration == myLocaleSelectionGen else { return }
            installedSpeechLocales = installed

            guard voiceActivationGeneration == entryVoiceGen else {
                publishProjection()
                return
            }

            if inputModality == .voice && voiceListeningIntentActive && !isMicMuted && !hasPendingOrInFlightHardStop(upTo: currentStopBarrier()) {
                if state == .listening && !hasActiveLiveVoiceUtterance {
                    if SpeechReadinessProbe.containsLocale(trimmed, in: installedSpeechLocales),
                       pendingVoiceActivationContext == nil,
                       let activeID = activeSpeechInputSessionID,
                       activeID == voiceActivationGeneration,
                       activeSpeechInputSessionReady,
                       let activeLocale = activeSpeechInputSessionLocale,
                       SpeechReadinessProbe.canonicalLocaleIdentifier(activeLocale)
                           == SpeechReadinessProbe.canonicalLocaleIdentifier(trimmed),
                       let audioLocale = activeAudioControllerLocale,
                       SpeechReadinessProbe.canonicalLocaleIdentifier(audioLocale)
                           == SpeechReadinessProbe.canonicalLocaleIdentifier(trimmed),
                       let existingBarrier = activeVoiceSessionStopBarrier,
                       isStopBarrierCurrent(existingBarrier) {
                        pendingVoiceLocaleSwitchOnListening = nil
                        activeSpeechInputSessionRequiresLocaleReconcile = false
                    } else if SpeechReadinessProbe.containsLocale(trimmed, in: installedSpeechLocales),
                              let pending = pendingVoiceActivationContext,
                              pending.generation == voiceActivationGeneration,
                              isStopBarrierCurrent(pending.stopBarrier),
                              SpeechReadinessProbe.canonicalLocaleIdentifier(pending.targetLocale)
                                  == SpeechReadinessProbe.canonicalLocaleIdentifier(trimmed) {
                        pendingVoiceLocaleSwitchOnListening = nil
                    } else {
                        pendingVoiceLocaleSwitchOnListening = nil
                        let stateGuard = VoiceActivationStateGuard(
                            entryState: state,
                            entryTurnGeneration: turnGeneration,
                            entryStateTransitionGeneration: stateTransitionGeneration,
                            requiredPausedReasonToClear: nil
                        )
                        let isTargetInstalled = SpeechReadinessProbe.containsLocale(trimmed, in: installedSpeechLocales)
                        let myActivationGen = advanceVoiceActivationGeneration(invalidatingSelf: !isTargetInstalled)
                        branchActivationGeneration = myActivationGen

                        if isTargetInstalled {
                            pendingVoiceActivationContext = (
                                generation: myActivationGen,
                                stopBarrier: myStopBarrier,
                                stateGuard: stateGuard,
                                targetLocale: SpeechReadinessProbe.canonicalLocaleIdentifier(trimmed)
                            )
                            defer {
                                if pendingVoiceActivationContext?.generation == myActivationGen {
                                    pendingVoiceActivationContext = nil
                                }
                            }
                            guard await startSpeechInputListeningFailClosed(
                                localeIdentifier: trimmed,
                                expectedActivationGeneration: myActivationGen,
                                expectedStopBarrier: myStopBarrier,
                                stateGuard: stateGuard
                            ) else {
                                return
                            }
                            let sessionStillOwnedAndLive: () -> Bool = {
                                self.voiceActivationGeneration == myActivationGen
                                    && self.isStopBarrierCurrent(myStopBarrier)
                                    && self.voiceListeningIntentActive
                                    && self.inputModality == .voice
                                    && !self.isMicMuted
                                    && self.activeSpeechInputSessionID == myActivationGen
                                    && self.activeSpeechInputSessionReady
                                    && (self.state == .listening || self.state == .thinking || self.state == .acting || self.state == .muted)
                            }
                            guard sessionStillOwnedAndLive() else {
                                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                                return
                            }
                            var restoredListeningFromMuted = (state == .muted)
                            if restoredListeningFromMuted {
                                state = .listening
                            }
                            let needsLocaleRestart: () -> Bool = {
                                SpeechReadinessProbe.canonicalLocaleIdentifier(self.selectedSpeechLocale)
                                    != SpeechReadinessProbe.canonicalLocaleIdentifier(trimmed)
                                    || !SpeechReadinessProbe.containsLocale(self.selectedSpeechLocale, in: self.installedSpeechLocales)
                            }

                            if speechLocaleSelectionGeneration != myLocaleSelectionGen {
                                if needsLocaleRestart() {
                                    activeSpeechInputSessionRequiresLocaleReconcile = true
                                    if state == .listening && !hasActiveLiveVoiceUtterance {
                                        if pendingVoiceActivationContext?.generation == myActivationGen {
                                            pendingVoiceActivationContext = nil
                                        }
                                        pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
                                        await applyPendingVoiceLocaleSwitchIfIdleListening()
                                        return
                                    }
                                } else {
                                    pendingVoiceLocaleSwitchOnListening = nil
                                    activeSpeechInputSessionRequiresLocaleReconcile = false
                                }
                            }

                            await audioController.startListening(localeIdentifier: trimmed)
                            guard sessionStillOwnedAndLive() else {
                                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                                return
                            }
                            activeAudioControllerLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(trimmed)
                            if state == .muted && activeSpeechInputSessionReady {
                                state = .listening
                                restoredListeningFromMuted = true
                            }
                            if pendingVoiceActivationContext?.generation == myActivationGen {
                                pendingVoiceActivationContext = nil
                            }
                            if speechLocaleSelectionGeneration != myLocaleSelectionGen {
                                if needsLocaleRestart() {
                                    activeSpeechInputSessionRequiresLocaleReconcile = true
                                    if state == .listening && !hasActiveLiveVoiceUtterance {
                                        pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
                                        await applyPendingVoiceLocaleSwitchIfIdleListening()
                                        return
                                    } else {
                                        pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
                                        if restoredListeningFromMuted {
                                            await syncCaptureSamplingMode()
                                            guard voiceActivationGeneration == myActivationGen,
                                                  isStopBarrierCurrent(myStopBarrier) else { return }
                                            publishProjection()
                                        }
                                        return
                                    }
                                } else {
                                    pendingVoiceLocaleSwitchOnListening = nil
                                    activeSpeechInputSessionRequiresLocaleReconcile = false
                                    await syncCaptureSamplingMode()
                                    guard voiceActivationGeneration == myActivationGen,
                                          isStopBarrierCurrent(myStopBarrier) else { return }
                                    publishProjection()
                                    return
                                }
                            }
                        } else {
                            let shouldPauseForMissingAsset = (state == .listening && voiceListeningIntentActive) || state == .muted
                            let priorSessionID = activeSpeechInputSessionID ?? lastUnstoppedSpeechInputSessionID
                            voiceListeningIntentActive = false
                            activeSpeechInputSessionID = nil
                            activeSpeechInputSessionReady = false
                            activeSpeechInputSessionLocale = nil
                            activeAudioControllerLocale = nil
                            activeSpeechInputSessionRequiresLocaleReconcile = false
                            activeVoiceSessionStopBarrier = nil
                            pendingVoiceLocaleSwitchOnListening = nil
                            if shouldPauseForMissingAsset && (state == .listening || state == .muted) {
                                state = .paused(.speechAssetMissing(localeIdentifier: trimmed))
                            }
                            retireCurrentSpeechSession()
                            await clearSpeculativePreviewIfNeeded()
                            await completeVoiceSessionTeardown(
                                DetachedVoiceSessionForTeardown(
                                    voiceGeneration: myActivationGen,
                                    sessionIDToStop: priorSessionID
                                )
                            )
                            guard voiceActivationGeneration == myActivationGen,
                                  speechLocaleSelectionGeneration == myLocaleSelectionGen else { return }
                        }
                    }
                } else if state == .thinking
                    || state == .acting
                    || (state == .listening && hasActiveLiveVoiceUtterance)
                    || (state == .muted && (pendingVoiceActivationContext != nil || (activeSpeechInputSessionID != nil && !activeSpeechInputSessionReady))) {
                    pendingVoiceLocaleSwitchOnListening = trimmed
                } else {
                    pendingVoiceLocaleSwitchOnListening = nil
                }
            } else {
                pendingVoiceLocaleSwitchOnListening = nil
                if !hasPendingOrInFlightHardStop(upTo: currentStopBarrier()) {
                    if !SpeechReadinessProbe.containsLocale(trimmed, in: installedSpeechLocales) {
                        if state == .muted {
                            state = .paused(.speechAssetMissing(localeIdentifier: trimmed))
                        }
                    } else if case .paused(.speechAssetMissing(let missingLocale)) = state {
                        await activateVoiceModality(
                            isUserInitiated: false,
                            expectedStopBarrier: myStopBarrier,
                            requiredPausedReasonToClear: .speechAssetMissing(localeIdentifier: missingLocale)
                        )
                        return
                    }
                }
            }
        } else if case .paused(.speechAssetMissing) = state {
            pendingVoiceLocaleSwitchOnListening = nil

            let supported = await activeSpeechAssets.supportedLocales()
            guard speechLocaleSelectionGeneration == myLocaleSelectionGen else { return }
            supportedSpeechLocales = supported

            let installed = await activeSpeechAssets.installedLocales()
            guard speechLocaleSelectionGeneration == myLocaleSelectionGen else { return }
            installedSpeechLocales = installed

            guard voiceActivationGeneration == entryVoiceGen else {
                publishProjection()
                return
            }

            guard case .paused(.speechAssetMissing(let missingLocale)) = state,
                  !hasPendingOrInFlightHardStop(upTo: currentStopBarrier()) else {
                publishProjection()
                return
            }
            if SpeechReadinessProbe.containsLocale(trimmed, in: installedSpeechLocales) {
                await activateVoiceModality(
                    isUserInitiated: false,
                    expectedStopBarrier: myStopBarrier,
                    requiredPausedReasonToClear: .speechAssetMissing(localeIdentifier: missingLocale)
                )
                return
            } else {
                state = .paused(.speechAssetMissing(localeIdentifier: trimmed))
            }
        }

        guard speechLocaleSelectionGeneration == myLocaleSelectionGen else { return }
        if let myActivationGen = branchActivationGeneration {
            guard voiceActivationGeneration == myActivationGen else { return }
        }
        await syncCaptureSamplingMode()
        guard speechLocaleSelectionGeneration == myLocaleSelectionGen else { return }
        if let myActivationGen = branchActivationGeneration {
            guard voiceActivationGeneration == myActivationGen else { return }
        }
        publishProjection()
    }

    public func setTTSPreferences(
        voiceID: String?,
        rate: Float,
        muted: Bool,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        let trimmedVoice = voiceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        ttsVoiceIdentifier = (trimmedVoice?.isEmpty == false) ? trimmedVoice : nil
        ttsRate = Self.normalizedTTSRate(rate)
        isTTSMuted = muted
        if let speechOutput {
            await speechOutput.configurePreferences(
                voiceIdentifier: ttsVoiceIdentifier,
                normalizedRate: ttsRate,
                isMuted: isTTSMuted
            )
        }
        if muted {
            await stopAllTTSImmediately()
        }
        publishProjection()
    }

    public func setAppearanceMode(
        _ mode: AppearanceMode,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        appearanceMode = mode
        publishProjection()
    }

    public func setHUDSnapCorner(
        _ corner: HUDSnapCorner,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        hudSnapCorner = corner
        publishProjection()
    }

    public func clearTurnInspector(expectedStopBarrier: StopBarrierSnapshot? = nil) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        turnInspectorBuffer.clear()
        publishProjection()
    }

    public func setEvalJSONLLoggingEnabled(
        _ enabled: Bool,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        await evalRecorder.setEnabled(enabled)
        isEvalJSONLLoggingEnabled = await evalRecorder.isEnabled()
        publishProjection()
    }

    // MARK: - Internal Configuration Restoration

    private func restorePersistedConfigurationIfNeeded() async {
        await restoreCustomInstructionsIfNeeded()

        if hasRestoredInitialConfiguration && hasLoadedPersistedEndpoints && !hasPendingEndpointsConvergence {
            return
        }
        var attemptedInitialRestoration = false
        if !hasRestoredInitialConfiguration && !hasExplicitModelSelectionOrInjection {
            attemptedInitialRestoration = true
            if let inFlight = initialRestorationTask {
                await inFlight.value
            } else {
                let activeRuleCount = activeCustomRules.count
                let switchCtrl = modelSwitchController
                let readinessCtrl = readinessController
                let explicitEval = hasExplicitEvalRecorder
                let recorder = evalRecorder
                let weakSelf = WeakSendableBox(self)

                let task = Self.makeInitialRestorationTask(
                    weakCoordinator: weakSelf,
                    switchController: switchCtrl,
                    readinessController: readinessCtrl,
                    activeCustomRuleCount: activeRuleCount,
                    hasExplicitEvalRecorder: explicitEval,
                    evalRecorder: recorder
                )
                initialRestorationTask = task
                await task.value
                if initialRestorationTask == task {
                    initialRestorationTask = nil
                }
            }
        }
        if (!hasLoadedPersistedEndpoints || hasPendingEndpointsConvergence)
            && (!attemptedInitialRestoration || hasExplicitModelSelectionOrInjection) {
            await ensurePersistedEndpointsLoadedAndAdopted()
        }
    }

    private func ensurePersistedEndpointsLoadedAndAdopted() async {
        if hasLoadedPersistedEndpoints && !hasPendingEndpointsConvergence {
            return
        }
        if let inFlight = persistedEndpointsLoadTask {
            onWaitingForPersistedEndpointsLoadForTesting?()
            await inFlight.value
            return
        }
        let switchCtrl = modelSwitchController
        let readinessCtrl = readinessController
        let entryCustomInstructionRevision = customInstructionRevision
        let entryCustomRuleDisclosedGeneration = activeCustomRuleDisclosedGeneration
        let activeRuleCount = activeCustomRules.count
        let entryStopBarrier = currentStopBarrier()
        let entryState = state
        let entryTurnGen = turnGeneration
        let entryStateGen = stateTransitionGeneration
        let weakSelf = WeakSendableBox(self)
        let task = Task {
            let snapshot = await switchCtrl.loadPersistedEndpointsSnapshot(
                activeCustomRuleCount: activeRuleCount,
                readinessController: readinessCtrl
            )
            if let coordinator = weakSelf.value {
                await coordinator.applyPersistedEndpointsSnapshotIfNeeded(
                    snapshot,
                    entryStopBarrier: entryStopBarrier,
                    entryState: entryState,
                    entryTurnGeneration: entryTurnGen,
                    entryStateTransitionGeneration: entryStateGen,
                    entryCustomInstructionRevision: entryCustomInstructionRevision,
                    entryCustomRuleDisclosedGeneration: entryCustomRuleDisclosedGeneration,
                    entryActiveCustomRuleCount: activeRuleCount
                )
            }
        }
        persistedEndpointsLoadTask = task
        onWaitingForPersistedEndpointsLoadForTesting?()
        await task.value
        if persistedEndpointsLoadTask == task {
            persistedEndpointsLoadTask = nil
        }
    }

    private func applyPersistedEndpointsSnapshotIfNeeded(
        _ snapshot: PersistedEndpointsSnapshot,
        entryStopBarrier: StopBarrierSnapshot? = nil,
        entryState: SessionState? = nil,
        entryTurnGeneration: UInt64? = nil,
        entryStateTransitionGeneration: UInt64? = nil,
        entryCustomInstructionRevision: UInt64? = nil,
        entryCustomRuleDisclosedGeneration: UInt64? = nil,
        entryActiveCustomRuleCount: Int? = nil
    ) async {
        guard snapshot.hasLoadedPersistedEndpoints else {
            return
        }
        if hasLoadedPersistedEndpoints && snapshot.controllerStateVersion < adoptedControllerStateVersion {
            return
        }
        let wasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints
        let preCommitSelection = savedModelSelection
        let preCommitActiveEndpoint = activeAdoptedEndpointConfig
        let activeEndpointIDForSelection: UUID? = {
            if case .configuredEndpoint(let id) = preCommitSelection {
                return id
            }
            return nil
        }()
        let preCommitActiveOriginKeyRevision = activeEndpointIDForSelection.map {
            adoptedEndpointActiveOriginKeyRevisions[$0, default: 0]
        } ?? 0
        let newActiveOriginKeyRevision = activeEndpointIDForSelection.map {
            snapshot.endpointActiveOriginKeyRevisions[$0, default: 0]
        } ?? 0
        let isSameVersionActiveMetadataObservation = wasLoadedPersistedEndpoints
            && snapshot.controllerStateVersion == adoptedControllerStateVersion
            && (!hasExplicitModelSelectionOrInjection || hasAdoptedExplicitModelSelectionOrInjection)
            && snapshot.selection == savedModelSelection
            && snapshot.selectionStateVersion == adoptedSelectionStateVersion
            && snapshot.directInjectedBackendToken == adoptedDirectInjectedBackendToken
            && Self.matchingEndpoint(for: savedModelSelection, in: snapshot.endpoints) == preCommitActiveEndpoint
            && newActiveOriginKeyRevision == preCommitActiveOriginKeyRevision
        guard !wasLoadedPersistedEndpoints
            || hasPendingEndpointsConvergence
            || isSameVersionActiveMetadataObservation
            || snapshot.controllerStateVersion > adoptedControllerStateVersion else {
            return
        }
        let previousEndpoints = endpointConfigurations
        let previousKeyRevisions = adoptedEndpointKeyRevisions
        let preCommitDirectInjectedToken = adoptedDirectInjectedBackendToken
        let outgoingBackendBeforeCommit = backend
        let myStopBarrier = entryStopBarrier ?? currentStopBarrier()
        let preOpState = entryState ?? state
        let expectedTurnGenAfterPreCutoff = entryTurnGeneration ?? turnGeneration
        let expectedStateGenAfterPreCutoff = entryStateTransitionGeneration ?? stateTransitionGeneration
        let committedModelSwitchSeq = modelSwitchSequence

        let canAdoptActiveResolution = (!hasExplicitModelSelectionOrInjection || hasAdoptedExplicitModelSelectionOrInjection)
            && (!wasLoadedPersistedEndpoints || snapshot.controllerStateVersion > adoptedControllerStateVersion)
            && snapshot.selectionStateVersion == adoptedSelectionStateVersion
            && snapshot.controllerStateVersion >= adoptedControllerStateVersion
            && snapshot.activeSelectionResolution.map { resolution in
                resolution.selection == savedModelSelection
                    && (adoptedDirectInjectedBackendToken == nil
                        || resolution.directInjectedBackendToken == adoptedDirectInjectedBackendToken
                        || (resolution.directInjectedBackendToken == nil
                            && snapshot.controllerStateVersion > adoptedControllerStateVersion
                            && newActiveOriginKeyRevision > preCommitActiveOriginKeyRevision))
            } == true

        hasLoadedPersistedEndpoints = true
        adoptEndpointsConvergenceState(
            hasPending: snapshot.hasPendingEndpointsConvergence,
            sequence: snapshot.endpointsConvergenceSequence
        )
        if hasAdoptedExplicitModelSelectionOrInjection {
            hasRestoredInitialConfiguration = true
        }
        endpointConfigurations = snapshot.endpoints
        adoptedEndpointKeyRevisions = snapshot.endpointKeyRevisions
        if !isSameVersionActiveMetadataObservation {
            adoptKeychainPersistenceMode(
                snapshot.keychainPersistenceMode,
                observationSequence: snapshot.keychainModeObservationSequence
            )
        }
        invalidateConnectionProbesForEndpointDiffs(
            previousEndpoints: previousEndpoints,
            newEndpoints: snapshot.endpoints,
            previousKeyRevisions: previousKeyRevisions,
            newKeyRevisions: snapshot.endpointKeyRevisions
        )
        if canAdoptActiveResolution,
           let resolution = snapshot.activeSelectionResolution {
            mergeOllamaLocalities(
                snapshot.ollamaLocalityStatuses,
                for: snapshot.endpoints,
                observationSequences: snapshot.ollamaLocalityObservationSequences,
                previousEndpoints: previousEndpoints,
                excludingEndpointIDs: []
            )
            adoptedEndpointActiveOriginKeyRevisions = snapshot.endpointActiveOriginKeyRevisions
            let nextActiveEndpoint = Self.matchingEndpoint(for: resolution.selection, in: snapshot.endpoints)
            activeAdoptedEndpointConfig = nextActiveEndpoint
            let previewBackendObservationAccepted: Bool = {
                guard !Self.backendsDiffer(outgoingBackendBeforeCommit, resolution.backend),
                      let probeSeq = resolution.backendReadinessObservationSequence else {
                    return true
                }
                return probeSeq >= latestAdoptedBackendReadinessSequence
            }()
            let effectiveReadiness = liveEffectiveReadiness(
                for: resolution,
                backendObservationAccepted: previewBackendObservationAccepted
            )
            let newlyRequiresExternalAck: Bool = {
                if case .requiresExternalRouteAcknowledgement = effectiveReadiness {
                    return true
                }
                return false
            }()
            let isNoOpConvergenceRetryForActiveExecution = wasLoadedPersistedEndpoints
                && resolution.selection == preCommitSelection
                && nextActiveEndpoint == preCommitActiveEndpoint
                && newActiveOriginKeyRevision == preCommitActiveOriginKeyRevision
                && resolution.directInjectedBackendToken == preCommitDirectInjectedToken
                && !(outgoingBackendBeforeCommit is FailClosedUnavailableModelBackend)
                && !newlyRequiresExternalAck
            if isNoOpConvergenceRetryForActiveExecution {
                if snapshot.selection == savedModelSelection,
                   snapshot.selectionStateVersion == adoptedSelectionStateVersion,
                   snapshot.directInjectedBackendToken == adoptedDirectInjectedBackendToken {
                    adoptedControllerStateVersion = max(adoptedControllerStateVersion, snapshot.controllerStateVersion)
                }
                _ = adoptBackendIndependentExternalOllamaReport(
                    from: resolution,
                    selection: savedModelSelection,
                    endpoints: snapshot.endpoints,
                    didReplaceBackend: false
                )
                rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
                provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                    rawProvenanceBadge,
                    selection: savedModelSelection,
                    endpoints: snapshot.endpoints,
                    imageAttached: false
                )
                readinessRefreshGeneration &+= 1
                publishProjection()
                await syncActiveBackendOllamaLocalityIfNeeded()
                return
            }
            backend = resolution.backend
            activeBackendOllamaRoute = (resolution.backend is any OllamaLocalitySynchronizing) ? .some(resolution.backendOllamaRoute) : nil
            let backendAdoption = adoptBackendIndependentExternalOllamaReport(
                from: resolution,
                selection: resolution.selection,
                endpoints: snapshot.endpoints,
                didReplaceBackend: Self.backendsDiffer(outgoingBackendBeforeCommit, resolution.backend)
            )
            let baseBadge = syncingBadgeWithLiveCustomInstructionCount(
                resolution.rawProvenanceBadge ?? resolution.provenanceBadge
            )
            rawProvenanceBadge = baseBadge
            var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
                baseBadge,
                selection: resolution.selection,
                endpoints: snapshot.endpoints,
                imageAttached: false
            )
            if resolution.isOllamaRouteMismatch,
               case .requiresExternalRouteAcknowledgement(let gateLocality) = resolution.effectiveReadiness {
                updatedBadge = Self.applyingExternalRouteWarning(updatedBadge, locality: gateLocality)
            }
            provenanceBadge = updatedBadge
            adoptedDirectInjectedBackendToken = resolution.directInjectedBackendToken
            adoptedSelectionStateVersion = max(adoptedSelectionStateVersion, resolution.selectionStateVersion)
            adoptedControllerStateVersion = max(
                adoptedControllerStateVersion,
                max(snapshot.controllerStateVersion, resolution.controllerStateVersion)
            )
            modelConfigRevision &+= 1
            readinessRefreshGeneration &+= 1
            let committedVersion = adoptedControllerStateVersion
            let currentBarrier = currentStopBarrier()
            let activeStopOrHardStopPending = hasPendingOrInFlightHardStop(upTo: currentBarrier)
            let barrierChangedSinceStart = !isStopBarrierCurrent(myStopBarrier)
                || hasPendingOrInFlightHardStop(upTo: myStopBarrier)
            let effectiveStopBarrier: StopBarrierSnapshot
            if barrierChangedSinceStart || state == .stopped {
                let resolvedEffectiveReadiness = liveEffectiveReadiness(
                    for: resolution,
                    backendObservationAccepted: backendAdoption.accepted
                )
                let executionConfigChanged = Self.didActiveExecutionConfigChange(
                    previousSelection: preCommitSelection,
                    previousBackend: outgoingBackendBeforeCommit,
                    previousActiveEndpoint: preCommitActiveEndpoint,
                    previousActiveKeyRevision: preCommitActiveOriginKeyRevision,
                    previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                    newResolution: resolution,
                    newActiveKeyRevision: newActiveOriginKeyRevision,
                    effectiveLocalities: ollamaLocalityStatuses,
                    resolvedEffectiveReadiness: resolvedEffectiveReadiness,
                    hasLiveUnacknowledgedBackendIndependentExternalLocality: activeUnacknowledgedBackendIndependentExternalOllamaLocality() != nil
                ).didChangeExecutionConfig
                if !activeStopOrHardStopPending
                    && (state == .thinking || state == .acting)
                    && executionConfigChanged {
                    effectiveStopBarrier = currentBarrier
                } else {
                    if modelSwitchSequence == committedModelSwitchSeq,
                       await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        await reconcileLateCommittedControllerState(
                            stopBarrier: myStopBarrier,
                            expectedModelSwitchSequence: committedModelSwitchSeq,
                            initialPreOpState: preOpState,
                            initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                            initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                        )
                        return
                    }
                    await syncActiveBackendOllamaLocalityIfNeeded()
                    await syncCaptureSamplingMode()
                    if modelSwitchSequence == committedModelSwitchSeq,
                       await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                        await reconcileLateCommittedControllerState(
                            stopBarrier: myStopBarrier,
                            expectedModelSwitchSequence: committedModelSwitchSeq,
                            initialPreOpState: preOpState,
                            initialExpectedTurnGeneration: expectedTurnGenAfterPreCutoff,
                            initialExpectedStateTransitionGeneration: expectedStateGenAfterPreCutoff
                        )
                        return
                    }
                    if modelSwitchSequence == committedModelSwitchSeq,
                       adoptedControllerStateVersion == committedVersion {
                        publishProjection()
                    }
                    return
                }
            } else {
                effectiveStopBarrier = myStopBarrier
            }
            var reconcileBaseline = (
                state: preOpState,
                turnGen: expectedTurnGenAfterPreCutoff,
                stateGen: expectedStateGenAfterPreCutoff
            )
            let preApplyStateGen = stateTransitionGeneration
            let handledEarly = await applyPostCommitActiveResolutionTransition(
                activeResolution: resolution,
                backendObservationAccepted: backendAdoption.accepted,
                expectedModelSwitchSequence: committedModelSwitchSeq,
                committedControllerStateVersion: committedVersion,
                stopBarrier: effectiveStopBarrier,
                preOpState: preOpState,
                outgoingBackend: outgoingBackendBeforeCommit,
                previousSelection: preCommitSelection,
                previousActiveEndpoint: preCommitActiveEndpoint,
                previousActiveKeyRevision: preCommitActiveOriginKeyRevision,
                previousDirectInjectedBackendToken: preCommitDirectInjectedToken,
                barrierChangedSinceStart: barrierChangedSinceStart,
                didCutOffActiveTurn: false,
                expectedTurnGenerationAfterPreCutoff: expectedTurnGenAfterPreCutoff,
                expectedStateTransitionGenerationAfterPreCutoff: expectedStateGenAfterPreCutoff,
                overrideNewActiveKeyRevision: newActiveOriginKeyRevision
            )
            if !handledEarly && stateTransitionGeneration != preApplyStateGen {
                reconcileBaseline = (state: state, turnGen: turnGeneration, stateGen: stateTransitionGeneration)
            }
            if handledEarly {
                if modelSwitchSequence == committedModelSwitchSeq,
                   await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                    await reconcileLateCommittedControllerState(
                        stopBarrier: myStopBarrier,
                        expectedModelSwitchSequence: committedModelSwitchSeq,
                        initialPreOpState: reconcileBaseline.state,
                        initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                        initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                    )
                }
                return
            }
            let writtenStateGen = stateTransitionGeneration
            await syncActiveBackendOllamaLocalityIfNeeded()
            await syncCaptureSamplingMode()
            if modelSwitchSequence == committedModelSwitchSeq,
               adoptedControllerStateVersion == committedVersion,
               isStopBarrierCurrent(effectiveStopBarrier),
               !hasPendingOrInFlightHardStop(upTo: effectiveStopBarrier),
               stateTransitionGeneration == writtenStateGen {
                publishProjection()
            }
            if modelSwitchSequence == committedModelSwitchSeq,
               await modelSwitchController.currentStateVersion() > adoptedControllerStateVersion {
                await reconcileLateCommittedControllerState(
                    stopBarrier: myStopBarrier,
                    expectedModelSwitchSequence: committedModelSwitchSeq,
                    initialPreOpState: reconcileBaseline.state,
                    initialExpectedTurnGeneration: reconcileBaseline.turnGen,
                    initialExpectedStateTransitionGeneration: reconcileBaseline.stateGen
                )
            }
            return
        } else if isSameVersionActiveMetadataObservation {
            await adoptSameVersionMetadataAndLocalityIfNeeded(
                outcomeKeychainMode: snapshot.keychainPersistenceMode,
                outcomeLocalities: snapshot.ollamaLocalityStatuses,
                outcomeLocalitySequences: snapshot.ollamaLocalityObservationSequences,
                outcomeHasLoadedPersistedEndpoints: snapshot.hasLoadedPersistedEndpoints,
                outcomeHasPendingEndpointsConvergence: snapshot.hasPendingEndpointsConvergence,
                outcomeEndpointsConvergenceSequence: snapshot.endpointsConvergenceSequence,
                activeResolution: snapshot.activeSelectionResolution,
                committedVersion: adoptedControllerStateVersion,
                keychainModeObservationSequence: snapshot.keychainModeObservationSequence,
                myStopBarrier: myStopBarrier,
                expectedCustomInstructionRevision: entryCustomInstructionRevision,
                expectedCustomRuleDisclosedGeneration: entryCustomRuleDisclosedGeneration,
                expectedActiveCustomRuleCount: entryActiveCustomRuleCount
            )
            return
        } else {
            let excludedIDs: Set<UUID> = snapshot.activeSelectionResolution != nil
                ? (activeEndpointIDForSelection.map { [$0] } ?? [])
                : []
            let previousActiveLocality = activeAdoptedOllamaLocality()
            let mergeResult = mergeOllamaLocalities(
                snapshot.ollamaLocalityStatuses,
                for: snapshot.endpoints,
                observationSequences: snapshot.ollamaLocalityObservationSequences,
                previousEndpoints: previousEndpoints,
                excludingEndpointIDs: excludedIDs
            )
            let activeLocalityChanged = (previousActiveLocality != activeAdoptedOllamaLocality())
            let activeLocalityAccepted = activeEndpointIDForSelection.map { mergeResult.acceptedEndpointIDs.contains($0) } ?? false
            if (!hasExplicitModelSelectionOrInjection || hasAdoptedExplicitModelSelectionOrInjection),
               snapshot.activeSelectionResolution == nil,
               snapshot.selection == savedModelSelection,
               snapshot.selectionStateVersion == adoptedSelectionStateVersion,
               snapshot.directInjectedBackendToken == adoptedDirectInjectedBackendToken {
                adoptedControllerStateVersion = max(adoptedControllerStateVersion, snapshot.controllerStateVersion)
                adoptedEndpointActiveOriginKeyRevisions = snapshot.endpointActiveOriginKeyRevisions
                activeAdoptedEndpointConfig = Self.matchingEndpoint(
                    for: savedModelSelection,
                    in: snapshot.endpoints
                )
            }
            let postUpdateAdoptedVersion = adoptedControllerStateVersion
            rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
            provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
                rawProvenanceBadge,
                selection: savedModelSelection,
                endpoints: snapshot.endpoints,
                imageAttached: false
            )
            readinessRefreshGeneration &+= 1
            if activeUnacknowledgedExternalOllamaLocality() != nil {
                if activeLocalityChanged {
                    let cutoffModelSwitchSeq = modelSwitchSequence
                    let cutoffAdoptedVersion = adoptedControllerStateVersion
                    let handledEarly = await applyActiveUnacknowledgedExternalOllamaCutoffIfNeeded(
                        stopBarrier: myStopBarrier,
                        canTransitionNonActiveState: !state.isPaused && state != .stopped,
                        stillCurrent: {
                            self.modelSwitchSequence == cutoffModelSwitchSeq
                                && self.adoptedControllerStateVersion == cutoffAdoptedVersion
                        }
                    )
                    await syncActiveBackendOllamaLocalityIfNeeded()
                    if handledEarly {
                        return
                    }
                } else if activeLocalityAccepted {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                }
            } else {
                if activeLocalityChanged && activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil {
                    latestUnacknowledgedRouteUnderlyingReadiness = nil
                }
                if activeLocalityAccepted || activeLocalityChanged {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                }
            }
            if !isStopBarrierCurrent(myStopBarrier) || hasPendingOrInFlightHardStop(upTo: myStopBarrier) {
                if modelSwitchSequence == committedModelSwitchSeq
                    && adoptedControllerStateVersion == postUpdateAdoptedVersion {
                    publishProjection()
                }
                return
            }
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  !hasPendingOrInFlightHardStop(upTo: myStopBarrier),
                  modelSwitchSequence == committedModelSwitchSeq,
                  adoptedControllerStateVersion == postUpdateAdoptedVersion,
                  stateTransitionGeneration == writtenStateGen else {
                return
            }
            publishProjection()
        }
    }

    private static func makeInitialRestorationTask(
        weakCoordinator: WeakSendableBox<SessionCoordinator>,
        switchController: ModelSwitchController,
        readinessController: SystemReadinessController,
        activeCustomRuleCount: Int,
        hasExplicitEvalRecorder: Bool,
        evalRecorder: any EvalRecording
    ) -> Task<Void, Never> {
        Task {
            let resolution = await switchController.restoreInitialSelection(
                activeCustomRuleCount: activeCustomRuleCount,
                readinessController: readinessController
            )
            let initialEvalEnabled: Bool? = hasExplicitEvalRecorder ? await evalRecorder.isEnabled() : nil
            if let coordinator = weakCoordinator.value {
                await coordinator.applyInitialRestorationIfUnclaimed(
                    resolution: resolution,
                    initialEvalEnabled: initialEvalEnabled
                )
            }
        }
    }

    private func applyInitialRestorationIfUnclaimed(
        resolution: ModelSwitchResolution,
        initialEvalEnabled: Bool?
    ) async {
        guard !hasRestoredInitialConfiguration && !hasExplicitModelSelectionOrInjection else {
            return
        }
        guard resolution.hasLoadedPersistedEndpoints || resolution.hasLoadedPersistedSelection else {
            return
        }
        let previousEndpoints = endpointConfigurations
        let previousKeyRevisions = adoptedEndpointKeyRevisions
        if resolution.hasLoadedPersistedEndpoints {
            hasLoadedPersistedEndpoints = true
            endpointConfigurations = resolution.endpoints
            mergeOllamaLocalities(
                resolution.ollamaLocalityStatuses,
                for: resolution.endpoints,
                observationSequences: resolution.ollamaLocalityObservationSequences,
                previousEndpoints: previousEndpoints
            )
            adoptedEndpointKeyRevisions = resolution.endpointKeyRevisions
            adoptedEndpointActiveOriginKeyRevisions = resolution.endpointActiveOriginKeyRevisions
            invalidateConnectionProbesForEndpointDiffs(
                previousEndpoints: previousEndpoints,
                newEndpoints: resolution.endpoints,
                previousKeyRevisions: previousKeyRevisions,
                newKeyRevisions: resolution.endpointKeyRevisions
            )
        }
        if resolution.hasLoadedPersistedSelection {
            if resolution.hasExplicitSelectionMutation {
                hasAdoptedExplicitModelSelectionOrInjection = true
            }
            isFirstLaunchModelDefault = resolution.isFirstLaunchDefault
            savedModelSelection = resolution.selection
            for bumpedID in vertexSelectionRegistry.commitSelection(resolution.selection) {
                connectionProbeSequenceByEndpointID[bumpedID, default: 0] &+= 1
            }
            let outgoingBackendBeforeCommit = backend
            backend = resolution.backend
            activeBackendOllamaRoute = (resolution.backend is any OllamaLocalitySynchronizing) ? .some(resolution.backendOllamaRoute) : nil
            _ = adoptBackendIndependentExternalOllamaReport(
                from: resolution,
                selection: resolution.selection,
                endpoints: endpointConfigurations,
                didReplaceBackend: Self.backendsDiffer(outgoingBackendBeforeCommit, resolution.backend)
            )
            let baseBadge = syncingBadgeWithLiveCustomInstructionCount(
                resolution.rawProvenanceBadge ?? resolution.provenanceBadge
            )
            rawProvenanceBadge = baseBadge
            var updatedBadge = enrichProvenanceBadgeWithMergedLocality(
                baseBadge,
                selection: resolution.selection,
                endpoints: endpointConfigurations,
                imageAttached: false
            )
            if resolution.isOllamaRouteMismatch,
               case .requiresExternalRouteAcknowledgement(let gateLocality) = resolution.effectiveReadiness {
                updatedBadge = Self.applyingExternalRouteWarning(updatedBadge, locality: gateLocality)
            }
            provenanceBadge = updatedBadge
            activeAdoptedEndpointConfig = Self.matchingEndpoint(
                for: resolution.selection,
                in: endpointConfigurations
            )
            adoptedDirectInjectedBackendToken = resolution.directInjectedBackendToken
            adoptedSelectionStateVersion = max(adoptedSelectionStateVersion, resolution.selectionStateVersion)
        } else {
            activeAdoptedEndpointConfig = Self.matchingEndpoint(
                for: savedModelSelection,
                in: endpointConfigurations
            )
        }
        hasRestoredInitialConfiguration = hasLoadedPersistedEndpoints && resolution.hasLoadedPersistedSelection
        adoptEndpointsConvergenceState(
            hasPending: resolution.hasPendingEndpointsConvergence,
            sequence: resolution.endpointsConvergenceSequence
        )
        adoptedControllerStateVersion = max(adoptedControllerStateVersion, resolution.controllerStateVersion)
        adoptKeychainPersistenceMode(
            resolution.keychainPersistenceMode,
            observationSequence: resolution.keychainModeObservationSequence
        )
        if let initialEvalEnabled {
            isEvalJSONLLoggingEnabled = initialEvalEnabled
        }
        modelConfigRevision &+= 1
        readinessRefreshGeneration &+= 1
        invalidatePendingVoiceActivationIfDisallowedByCurrentState()
        publishProjection()
        await syncActiveBackendOllamaLocalityIfNeeded()
    }

    // MARK: - Internal Turn Execution Pipeline

    private func executeTurnPipeline(
        userUtterance: String,
        turnID: UUID,
        generation: UInt64,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        let myStopBarrier = expectedStopBarrier ?? currentStopBarrier()
        defer {
            if activeTurnDisclosedImageAttached?.turnGeneration == generation {
                activeTurnDisclosedImageAttached = nil
            }
        }
        await restoreCustomInstructionsIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier), turnGeneration == generation else {
            return
        }

        // 1. Pre-capture Accessibility TCC check (zero OS prompts).
        let captureCheck = permissionMonitor.preflightCapture(requiresScreenRecording: false)
        refreshCachedPermissions()
        if case .denied(let deniedPerm) = captureCheck {
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.permissionRevoked(deniedPerm))
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier), turnGeneration == generation else {
                return
            }
            publishProjection()
            return
        }

        // 2. Issue abort token & enter `.thinking` (starts 2 fps SCStream when Screen Recording is granted).
        guard isStopBarrierCurrent(myStopBarrier), turnGeneration == generation else {
            return
        }
        abortController.setActingState(false)
        let thinkingToken = abortController.issueToken(isSessionActing: false)
        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
            return
        }
        state = .thinking
        await syncCaptureSamplingMode()
        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
            return
        }
        publishProjection()

        let currentBackend = backend
        let currentSelection = savedModelSelection
        let currentEndpoints = endpointConfigurations

        // 3. Verify persisted configuration loaded + backend readiness & Ollama external-route acknowledgement gate (zero silent fallback).
        if shouldFailClosedForUnloadedPersistedConfiguration(selection: currentSelection) {
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                return
            }
            publishProjection()
            return
        }

        var readiness: BackendReadiness = .ready
        var activeOllamaGate: OllamaRouteGateEvaluation? = nil
        var activeOllamaGateAccepted = true
        var evaluatedTurnRoute: OllamaRouteDescriptor? = nil

        for _ in 0..<4 {
            let evalEndpoints = endpointConfigurations
            evaluatedTurnRoute = {
                guard case .configuredEndpoint(let id) = currentSelection,
                      let ep = evalEndpoints.first(where: { $0.id == id }),
                      ep.preset == .ollama else {
                    return nil
                }
                return OllamaRouteDescriptor(endpoint: ep)
            }()
            let turnVertexID = vertexEndpointIDIfVertex(selection: currentSelection, in: evalEndpoints)
            let turnVertexProbe = turnVertexID.map { registerVertexProbeAbortToken(for: $0, parentToken: thinkingToken) }
            defer {
                if let turnVertexID, let turnVertexProbe {
                    unregisterVertexProbeAbortToken(for: turnVertexID, runID: turnVertexProbe.runID)
                }
            }
            (readiness, activeOllamaGate) = await readinessController.evaluateBackendReadiness(
                backend: currentBackend,
                selection: currentSelection,
                endpoints: evalEndpoints,
                ollamaLocalityStatuses: ollamaLocalityStatuses,
                ollamaLocalityObservationSequences: latestAdoptedOllamaLocalitySequenceByEndpointID,
                probeAbortToken: turnVertexProbe?.token ?? .never
            )
            if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                await syncCaptureSamplingMode()
                return
            }
            activeOllamaGateAccepted = true
            if let gate = activeOllamaGate,
               gate.isFreshLocalityObservation,
               let obsSeq = gate.localityObservationSequence {
                let mergeResult = mergeSingleOllamaLocality(
                    gate.localityStatus,
                    for: gate.endpointID,
                    observationSequence: obsSeq
                )
                activeOllamaGateAccepted = mergeResult.accepted
                if mergeResult.didChange || mergeResult.sequenceAdvanced {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }
                }
                if !mergeResult.accepted,
                   !gate.isRouteMismatch,
                   activeUnacknowledgedExternalOllamaLocality() == nil,
                   case .requiresExternalRouteAcknowledgement = readiness {
                    continue
                }
            }
            break
        }
        if activeOllamaGateAccepted {
            let isSameBackendAndRouteForTurn: Bool = {
                guard !Self.backendsDiffer(currentBackend, backend),
                      savedModelSelection == currentSelection else {
                    return false
                }
                guard let evaluatedTurnRoute else {
                    return true
                }
                guard case .configuredEndpoint(let id) = savedModelSelection,
                      let currentEp = endpointConfigurations.first(where: { $0.id == id }),
                      currentEp.preset == .ollama else {
                    return false
                }
                return OllamaRouteDescriptor(endpoint: currentEp) == evaluatedTurnRoute
            }()
            updateActiveBackendIndependentExternalOllamaReport(
                from: activeOllamaGate,
                endpoints: endpointConfigurations,
                isSameBackendAndRoute: isSameBackendAndRouteForTurn
            )
        }

        if !activeOllamaGateAccepted,
           isExternalOllamaGateSupersededByNewerLocalOrAcknowledgement(activeOllamaGate),
           case .requiresExternalRouteAcknowledgement = readiness {
            pendingResumeUtterance = nil
            await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                await syncCaptureSamplingMode()
                return
            }
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                return
            }
            publishProjection()
            return
        }

        switch effectiveReadinessWithLiveExternalOllamaGate(
            readiness,
            underlyingDiagnostic: activeOllamaGate?.underlyingBackendReadiness,
            isStructuralRouteMismatch: activeOllamaGate?.isRouteMismatch == true || activeOllamaGate == nil
        ) {
        case .ready:
            break
        case .unavailable(let reason):
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelUnavailable(reason))
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                return
            }
            publishProjection()
            return
        case .authRequired:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.authRequired)
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                return
            }
            publishProjection()
            return
        case .quotaOrRateLimited:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.quotaOrRateLimited)
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                return
            }
            publishProjection()
            return
        case .networkError:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.networkError)
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                return
            }
            publishProjection()
            return
        case .requiresExternalRouteAcknowledgement(let localityStatus):
            let rawBadge = await currentBackend.provenance(
                activeCustomRuleCount: activeCustomRules.count,
                imageAttached: false
            )
            if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                await syncCaptureSamplingMode()
                return
            }
            if case .configuredEndpoint(let endpointID) = currentSelection,
               let activeOllamaGate,
               activeOllamaGate.isFreshLocalityObservation,
               let obsSeq = activeOllamaGate.localityObservationSequence {
                let mergeResult = mergeSingleOllamaLocality(
                    localityStatus,
                    for: endpointID,
                    observationSequence: obsSeq
                )
                if mergeResult.didChange || mergeResult.sequenceAdvanced {
                    await syncActiveBackendOllamaLocalityIfNeeded()
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }
                }
            }
            if isExternalOllamaGateSupersededByNewerLocalOrAcknowledgement(activeOllamaGate) {
                pendingResumeUtterance = nil
                await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    await syncCaptureSamplingMode()
                    return
                }
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
                return
            }
            let syncedRawBadge = syncingBadgeWithLiveCustomInstructionCount(rawBadge)
            rawProvenanceBadge = syncedRawBadge
            let enrichedBadge = enrichProvenanceBadgeWithMergedLocality(
                syncedRawBadge,
                selection: currentSelection,
                endpoints: endpointConfigurations,
                imageAttached: false
            )
            provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: localityStatus)
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                return
            }
            publishProjection()
            return
        }

        let capabilities = await currentBackend.capabilities()
        if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
            await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
            await syncCaptureSamplingMode()
            return
        }

        var verifiedActStepsInTurn = 0
        var consecutiveZeroDeltaStrikes = 0
        var retryTargetRectQuartzPt: CGRect? = nil
        var consecutivePreFireDriftDrops = 0
        var stepTurnID = turnID
        var priorTurnHistoryEntries: [String] = stepHistorySummary.map { entry in
            entry.hasPrefix("[prior-turn]") ? entry : "[prior-turn] \(entry)"
        }
        var didCheckFrontmostPIDForTurn = false
        var currentTurnStepHistory: [String] = []
        let interruptedGoalStepEntry: String?
        if isExecutingMidTaskCorrection {
            isExecutingMidTaskCorrection = false
            if let interruptedGoal = activeTaskGoalSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
               !interruptedGoal.isEmpty,
               interruptedGoal != userUtterance {
                interruptedGoalStepEntry = "[current-turn interrupted-goal] Original task: \"\(interruptedGoal)\" — apply new UserUtterance as mid-task correction and complete any unapplied part on current UI"
            } else {
                interruptedGoalStepEntry = nil
            }
        } else {
            interruptedGoalStepEntry = nil
        }

        while true {
            if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                await syncCaptureSamplingMode()
                return
            }

            // Re-verify Accessibility TCC before each observation step (zero OS prompts).
            let loopCaptureCheck = permissionMonitor.preflightCapture(requiresScreenRecording: false)
            refreshCachedPermissions()
            if case .denied(let deniedPerm) = loopCaptureCheck {
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.permissionRevoked(deniedPerm))
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
                return
            }

            if state != .thinking {
                state = .thinking
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
            }

            // 4. Capture local AX / multimodal snapshot & enforce Screen Recording / captureROIPNG / R2-B1 rules.
            snapshotEpochCounter &+= 1
            let requestedEpoch = snapshotEpochCounter
            let screenRecGrantedBeforeCapture = permissionMonitor.isGranted(.screenRecording)

            var snapshot: ObservationSnapshot
            var preActionLumaFromCapture: LumaGrid64x36? = nil
            var policyEval: VisualTurnEvaluation

            if let multimodal = perception as? any MultimodalPerceptionCapturing {
                if screenRecGrantedBeforeCapture {
                    let captureRequest = MultimodalCaptureRequest(
                        epoch: requestedEpoch,
                        userUtterance: userUtterance,
                        backendAcceptsStillImages: capabilities.acceptsStillImages,
                        retryTargetRectQuartzPt: retryTargetRectQuartzPt,
                        forceRegionInspection: retryTargetRectQuartzPt != nil
                    )
                    snapshot = await multimodal.captureMultimodalSnapshot(captureRequest)
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }

                    policyEval = VisualTurnPolicy.evaluate(
                        snapshot: snapshot,
                        userUtterance: userUtterance,
                        retryTargetRectQuartzPt: retryTargetRectQuartzPt
                    )

                    // Precedence 1: Screen Recording TCC revoked mid-capture on a turn requiring pixels.
                    if policyEval.requiresScreenPixels && !permissionMonitor.isGranted(.screenRecording) {
                        refreshCachedPermissions()
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = .paused(.permissionRevoked(.screenRecording))
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }

                    if let screenCapturer,
                       policyEval.wantsVisualAttachment,
                       capabilities.acceptsStillImages,
                       snapshot.roiImagePNG == nil {
                        let effectiveScope: ROICropScope = (policyEval.requestedCropScope == .omitted)
                            ? .focusedWindowOrDirtyROI(maxLongestEdgePx: VisualTurnPolicy.focusedWindowMaxLongestEdgePx)
                            : policyEval.requestedCropScope
                        let captured = await screenCapturer.captureROIPNG(
                            scope: effectiveScope,
                            preferredWindowID: snapshot.windowID,
                            preferredWindowBoundsQuartzPt: snapshot.windowBoundsQuartzPt,
                            cropID: "roi_current"
                        )
                        if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                            await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                            await syncCaptureSamplingMode()
                            return
                        }
                        guard let captured else {
                            refreshCachedPermissions()
                            pendingVoiceLocaleSwitchOnListening = nil
                            state = permissionMonitor.isGranted(.screenRecording)
                                ? .paused(.targetAmbiguousOrStalled)
                                : .paused(.permissionRevoked(.screenRecording))
                            await syncCaptureSamplingMode()
                            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                                return
                            }
                            publishProjection()
                            return
                        }
                        snapshot.roiCrop = captured.crop
                        snapshot.roiImagePNG = captured.pngData
                        snapshot.lumaGridHash64x36 = captured.lumaGrid.quantizedHash
                        preActionLumaFromCapture = captured.lumaGrid
                    } else if policyEval.wantsVisualAttachment,
                              capabilities.acceptsStillImages,
                              snapshot.roiImagePNG == nil {
                        // Precedence 2: Multimodal capture failed to obtain ROI PNG (re-check TCC vs vanished window).
                        refreshCachedPermissions()
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = permissionMonitor.isGranted(.screenRecording)
                            ? .paused(.targetAmbiguousOrStalled)
                            : .paused(.permissionRevoked(.screenRecording))
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }
                } else {
                    // Screen Recording is denied: capture AX-only (0 ScreenCaptureKit calls) to check if pixels are required.
                    snapshot = await multimodal.captureSnapshot(epoch: requestedEpoch)
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }
                    policyEval = VisualTurnPolicy.evaluate(
                        snapshot: snapshot,
                        userUtterance: userUtterance,
                        retryTargetRectQuartzPt: retryTargetRectQuartzPt
                    )
                    // Precedence 1: Zero silent fallback to AX-only when OCR or visual attachment is needed.
                    if policyEval.requiresScreenPixels {
                        refreshCachedPermissions()
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = .paused(.permissionRevoked(.screenRecording))
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }
                }
            } else {
                snapshot = await perception.captureSnapshot(epoch: requestedEpoch)
                if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                policyEval = VisualTurnPolicy.evaluate(
                    snapshot: snapshot,
                    userUtterance: userUtterance,
                    retryTargetRectQuartzPt: retryTargetRectQuartzPt
                )

                // Precedence 1: Screen Recording TCC denied/revoked when screen pixels are required.
                if policyEval.requiresScreenPixels && !permissionMonitor.isGranted(.screenRecording) {
                    refreshCachedPermissions()
                    pendingVoiceLocaleSwitchOnListening = nil
                    state = .paused(.permissionRevoked(.screenRecording))
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return
                }

                // Precedence 2: If an explicit ScreenCapturing service is wired, capture pixels / ROI PNG on demand.
                if let screenCapturer,
                   policyEval.requiresScreenPixels,
                   snapshot.roiImagePNG == nil {
                    let effectiveScope: ROICropScope = (policyEval.requestedCropScope == .omitted)
                        ? .focusedWindowOrDirtyROI(maxLongestEdgePx: VisualTurnPolicy.focusedWindowMaxLongestEdgePx)
                        : policyEval.requestedCropScope
                    let captured = await screenCapturer.captureROIPNG(
                        scope: effectiveScope,
                        preferredWindowID: snapshot.windowID,
                        preferredWindowBoundsQuartzPt: snapshot.windowBoundsQuartzPt,
                        cropID: "roi_current"
                    )
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }
                    guard let captured else {
                        refreshCachedPermissions()
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = permissionMonitor.isGranted(.screenRecording)
                            ? .paused(.targetAmbiguousOrStalled)
                            : .paused(.permissionRevoked(.screenRecording))
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }
                    preActionLumaFromCapture = captured.lumaGrid
                    snapshot.lumaGridHash64x36 = captured.lumaGrid.quantizedHash
                    if policyEval.wantsVisualAttachment && capabilities.acceptsStillImages {
                        snapshot.roiCrop = captured.crop
                        snapshot.roiImagePNG = captured.pngData
                    }
                }
            }

            latestObservationSnapshot = snapshot
            requiresFreshObservationOnResume = false
            if !didCheckFrontmostPIDForTurn {
                didCheckFrontmostPIDForTurn = true
                if let currentPID = snapshot.frontmostPID {
                    if let previousPID = lastStepHistoryFrontmostPID,
                       previousPID != currentPID,
                       interruptedGoalStepEntry == nil {
                        stepHistorySummary.removeAll()
                        priorTurnHistoryEntries.removeAll()
                    }
                    lastStepHistoryFrontmostPID = currentPID
                }
            }

            let referencedBundles = Self.extractReferencedTargetBundleIDs(
                utterance: userUtterance,
                snapshot: snapshot,
                runningApplications: runningAppResolver.runningRegularApplications()
            )

            // 5. Enforce §5.4 Row 5 & Precedence 3 (R2-B1): block text-only models immediately before model/motor
            //    execution when pure visual canvas grounding (or sparse AX with 0 OCR candidates) is required.
            if !capabilities.acceptsStillImages && policyEval.requiresVisualCanvasGrounding {
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.visionUnsupported)
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
                return
            }

            // Enforce §5.4 Row 1 & Row 5: strip roiImagePNG whenever visual attachment is omitted or unsupported.
            var promptSnapshot = snapshot
            if !policyEval.wantsVisualAttachment || !capabilities.acceptsStillImages {
                promptSnapshot.roiImagePNG = nil
            }

            // Budget prompt, evicting prior-turn screenshots, & emit Provenance + 5-turn Inspector entry before transmission.
            // Guard against concurrent custom-instruction edits/deletions across awaits with a bounded rebuild loop.
            let isAppleFM = (currentBackend.id == .appleFoundationModels)
            let backendForCounting = currentBackend
            let turnScopedStepHistory: [String]
            if let interruptedGoalStepEntry {
                turnScopedStepHistory = [interruptedGoalStepEntry] + Array((priorTurnHistoryEntries + currentTurnStepHistory).suffix(2))
            } else {
                turnScopedStepHistory = Array((priorTurnHistoryEntries + currentTurnStepHistory).suffix(3))
            }

            var finalBudgeted: BudgetedTurnPrompt?
            var finalUpdatedBadge: ProvenanceBadge?
            var finalImageAttached = false

            for _ in 0..<8 {
                let expectedRevision = customInstructionRevision
                let storeSnapshot = await customInstructionStore.loadSnapshot()
                if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if customInstructionRevision != expectedRevision {
                    continue
                }
                let turnEnabledSignature: [EnabledCustomRuleDisclosureSignature]?
                let resolvedRuleLines: [String]
                if storeSnapshot.loadSucceededCleanly {
                    turnEnabledSignature = Self.enabledCustomRuleDisclosureSignature(from: storeSnapshot.rules)
                    resolvedRuleLines = CustomInstructionRuleValidator.resolveActiveRules(
                        from: storeSnapshot.rules,
                        frontmostBundleID: snapshot.frontmostBundleID,
                        targetBundleIDsInUtterance: referencedBundles
                    )
                    .map(\.formattedPromptRuleLine)
                    .filter { !$0.isEmpty }
                } else {
                    turnEnabledSignature = nil
                    resolvedRuleLines = []
                }

                let candidateBudgeted = await contextBudgeter.buildTurnPrompt(
                    snapshot: promptSnapshot,
                    userUtterance: userUtterance,
                    activeCustomRules: resolvedRuleLines,
                    stepHistorySummary: turnScopedStepHistory,
                    capabilities: capabilities,
                    isAppleFM: isAppleFM,
                    tokenCounter: { payload in
                        await backendForCounting.countTokens(for: payload)
                    }
                )

                if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if customInstructionRevision != expectedRevision {
                    continue
                }

                let candidateImageAttached = (candidateBudgeted.payload.roiImagePNG != nil)
                let rawBadge = await currentBackend.provenance(
                    activeCustomRuleCount: candidateBudgeted.payload.activeCustomRules.count,
                    imageAttached: candidateImageAttached
                )
                let liveBackendRoute: OllamaRouteDescriptor??
                if let syncBackend = currentBackend as? any OllamaLocalitySynchronizing {
                    liveBackendRoute = .some(await syncBackend.ollamaRouteDescriptor())
                } else {
                    liveBackendRoute = nil
                }
                if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if customInstructionRevision != expectedRevision {
                    continue
                }

                let candidateUpdatedBadge = enrichProvenanceBadgeWithMergedLocality(
                    rawBadge,
                    selection: currentSelection,
                    endpoints: currentEndpoints,
                    imageAttached: candidateImageAttached,
                    backendRouteOverride: liveBackendRoute
                )
                guard customInstructionRevision == expectedRevision else {
                    continue
                }

                let effectiveLoadedRules = storeSnapshot.loadSucceededCleanly ? storeSnapshot.rules : []
                customInstructionSnapshotGeneration &+= 1
                customInstructionRules = effectiveLoadedRules
                customInstructionBudget = CustomInstructionTokenEstimator.evaluateBudget(
                    rules: effectiveLoadedRules,
                    hardCapTokens: storeSnapshot.hardTokenCap
                )
                if let loadError = storeSnapshot.loadError {
                    customInstructionValidationMessage = loadError.localizedDescription
                    isCustomInstructionValidationMessageFromLoadError = true
                } else if storeSnapshot.loadSucceededCleanly && isCustomInstructionValidationMessageFromLoadError {
                    customInstructionValidationMessage = nil
                    isCustomInstructionValidationMessageFromLoadError = false
                }
                activeCustomRules = candidateBudgeted.payload.activeCustomRules
                turnDisclosedEnabledRulesSignature = turnEnabledSignature
                activeCustomRuleDisclosedGeneration &+= 1
                activeBackendOllamaRoute = (currentBackend is any OllamaLocalitySynchronizing) ? liveBackendRoute : nil
                rawProvenanceBadge = rawBadge
                activeTurnDisclosedImageAttached = (turnGeneration: generation, imageAttached: candidateImageAttached)
                finalBudgeted = candidateBudgeted
                finalUpdatedBadge = candidateUpdatedBadge
                finalImageAttached = candidateImageAttached
                break
            }

            guard let budgeted = finalBudgeted, let updatedBadge = finalUpdatedBadge else {
                pendingResumeUtterance = nil
                await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    await syncCaptureSamplingMode()
                    return
                }
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
                return
            }

            let imageAttached = finalImageAttached
            provenanceBadge = updatedBadge

            let inspectorEntry = TurnInspectorEntry(
                turnID: stepTurnID,
                timestamp: Date(),
                backendBrainLabel: updatedBadge.brainLabel,
                systemContractText: budgeted.payload.systemContract,
                activeCustomRules: budgeted.payload.activeCustomRules,
                activeCustomRuleCount: budgeted.payload.activeCustomRules.count,
                userTranscript: budgeted.payload.userUtterance,
                candidateRowsSent: budgeted.payload.candidates.map(TurnInspectorBuffer.formatCandidateRow),
                imageAttached: imageAttached,
                roiImagePNG: budgeted.payload.roiImagePNG,
                imageDimsPx: budgeted.payload.roiImageDimsPx,
                promptTokens: budgeted.estimatedInputTokens
            )
            turnInspectorBuffer.record(inspectorEntry)
            publishProjection()

            // 6. Stream `ModelBackend.decide` with strict M5b stale-epoch rejection.
            let request = DecisionRequest(
                turnID: stepTurnID,
                snapshotEpoch: snapshot.epoch,
                payload: budgeted.payload,
                activeLanguageCode: Self.bcp47LanguageCode(from: selectedSpeechLocale),
                maxResponseTokens: budgeted.maxResponseTokens
            )

            var completedDecision: StepDecision?
            var decideTokenAbortedAtExit = false
            let stepVertexID: UUID? = vertexEndpointIDIfVertex(
                selection: currentSelection,
                in: endpointConfigurations
            ) ?? {
                if case .geminiVertex(let backendEndpointID) = currentBackend.id {
                    return backendEndpointID
                }
                return nil
            }()
            do {
                await awaitPendingBackendCancellations(for: currentBackend)
                if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if shouldFailClosedForUnloadedPersistedConfiguration(selection: currentSelection) {
                    pendingVoiceLocaleSwitchOnListening = nil
                    state = .paused(.modelChanged)
                    requiresFreshObservationOnResume = true
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return
                }
                if case .configuredEndpoint(let activeEndpointID) = currentSelection,
                   let liveEndpoint = endpointConfigurations.first(where: { $0.id == activeEndpointID }),
                   liveEndpoint.preset == .ollama,
                   !liveEndpoint.externalRouteAcknowledged,
                   let liveLocality = ((ollamaLocalityStatuses[activeEndpointID].flatMap { $0.isVerifiedLocal ? nil : $0 })
                       ?? activeUnacknowledgedBackendIndependentExternalOllamaLocality(
                           selection: currentSelection,
                           endpoints: endpointConfigurations
                       )) {
                    let enrichedBadge = readinessController.enrichProvenanceBadge(
                        rawProvenanceBadge,
                        selection: currentSelection,
                        endpoints: endpointConfigurations,
                        ollamaLocalityStatuses: ollamaLocalityStatuses,
                        imageAttached: imageAttached
                    )
                    provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: liveLocality, imageAttached: imageAttached)
                    pendingVoiceLocaleSwitchOnListening = nil
                    state = .paused(.modelChanged)
                    requiresFreshObservationOnResume = true
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return
                }
                if case .configuredEndpoint(let activeEndpointID) = currentSelection,
                   let syncBackend = currentBackend as? any OllamaLocalitySynchronizing {
                    while true {
                        let backendRoute = await syncBackend.ollamaRouteDescriptor()
                        if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                            await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                            await syncCaptureSamplingMode()
                            return
                        }
                        activeBackendOllamaRoute = .some(backendRoute)
                        let liveEndpoint = endpointConfigurations.first(where: { $0.id == activeEndpointID })
                        let involvesOllama = (liveEndpoint?.preset == .ollama) || (backendRoute?.preset == .ollama)
                        guard involvesOllama else {
                            break
                        }
                        guard let liveEndpoint,
                              let backendRoute,
                              OllamaRouteDescriptor(endpoint: liveEndpoint) == backendRoute,
                              let liveLocality = ollamaLocalityStatuses[activeEndpointID] else {
                            let mismatchLocality = OllamaLocalityStatus.externalUnverifiedRoute(
                                reason: "Active backend route does not match configured Ollama endpoint route."
                            )
                            let enrichedBadge = readinessController.enrichProvenanceBadge(
                                rawProvenanceBadge,
                                selection: currentSelection,
                                endpoints: endpointConfigurations,
                                ollamaLocalityStatuses: ollamaLocalityStatuses,
                                imageAttached: imageAttached
                            )
                            provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: mismatchLocality, imageAttached: imageAttached)
                            pendingVoiceLocaleSwitchOnListening = nil
                            state = .paused(.modelChanged)
                            requiresFreshObservationOnResume = true
                            await syncCaptureSamplingMode()
                            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                                return
                            }
                            publishProjection()
                            return
                        }
                        if !liveEndpoint.externalRouteAcknowledged && !liveLocality.isVerifiedLocal {
                            let enrichedBadge = readinessController.enrichProvenanceBadge(
                                rawProvenanceBadge,
                                selection: currentSelection,
                                endpoints: endpointConfigurations,
                                ollamaLocalityStatuses: ollamaLocalityStatuses,
                                imageAttached: imageAttached
                            )
                            provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: liveLocality, imageAttached: imageAttached)
                            pendingVoiceLocaleSwitchOnListening = nil
                            state = .paused(.modelChanged)
                            requiresFreshObservationOnResume = true
                            await syncCaptureSamplingMode()
                            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                                return
                            }
                            publishProjection()
                            return
                        }
                        let revBefore = activeOllamaLocalityRevision
                        let routeMatched = await syncBackend.synchronizeOllamaLocalityStatus(
                            liveLocality,
                            expectedRoute: OllamaRouteDescriptor(endpoint: liveEndpoint),
                            observationSequence: latestAdoptedOllamaLocalitySequenceByEndpointID[activeEndpointID] ?? 0
                        )
                        if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                            await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                            await syncCaptureSamplingMode()
                            return
                        }
                        if !routeMatched {
                            let mismatchLocality = OllamaLocalityStatus.externalUnverifiedRoute(
                                reason: "Active backend route does not match configured Ollama endpoint route."
                            )
                            let enrichedBadge = readinessController.enrichProvenanceBadge(
                                rawProvenanceBadge,
                                selection: currentSelection,
                                endpoints: endpointConfigurations,
                                ollamaLocalityStatuses: ollamaLocalityStatuses,
                                imageAttached: imageAttached
                            )
                            provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: mismatchLocality, imageAttached: imageAttached)
                            pendingVoiceLocaleSwitchOnListening = nil
                            state = .paused(.modelChanged)
                            requiresFreshObservationOnResume = true
                            await syncCaptureSamplingMode()
                            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                                return
                            }
                            publishProjection()
                            return
                        }
                        if activeOllamaLocalityRevision == revBefore {
                            break
                        }
                    }
                }
                if case .configuredEndpoint(let activeEndpointID) = currentSelection,
                   let liveEndpoint = endpointConfigurations.first(where: { $0.id == activeEndpointID }),
                   liveEndpoint.preset == .ollama,
                   !liveEndpoint.externalRouteAcknowledged,
                   let liveLocality = ((ollamaLocalityStatuses[activeEndpointID].flatMap { $0.isVerifiedLocal ? nil : $0 })
                       ?? activeUnacknowledgedBackendIndependentExternalOllamaLocality(
                           selection: currentSelection,
                           endpoints: endpointConfigurations
                       )) {
                    let enrichedBadge = readinessController.enrichProvenanceBadge(
                        syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge),
                        selection: currentSelection,
                        endpoints: endpointConfigurations,
                        ollamaLocalityStatuses: ollamaLocalityStatuses,
                        imageAttached: imageAttached
                    )
                    provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: liveLocality, imageAttached: imageAttached)
                    pendingVoiceLocaleSwitchOnListening = nil
                    state = .paused(.modelChanged)
                    requiresFreshObservationOnResume = true
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return
                }
                let preDecideBadge = enrichProvenanceBadgeWithMergedLocality(
                    syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge),
                    selection: currentSelection,
                    endpoints: endpointConfigurations,
                    imageAttached: imageAttached
                )
                if provenanceBadge != preDecideBadge {
                    provenanceBadge = preDecideBadge
                    publishProjection()
                }
                let decideVertexRegistration = stepVertexID.map {
                    registerVertexProbeAbortToken(for: $0, parentToken: thinkingToken)
                }
                let effectiveDecideToken = decideVertexRegistration?.token ?? thinkingToken
                defer {
                    decideTokenAbortedAtExit = effectiveDecideToken.isAborted
                    if let stepVertexID, let decideVertexRegistration {
                        unregisterVertexProbeAbortToken(
                            for: stepVertexID,
                            runID: decideVertexRegistration.runID
                        )
                    }
                }
                if effectiveDecideToken.isAborted && !thinkingToken.isAborted {
                    transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                    await syncCaptureSamplingMode()
                    return
                }
                let stream = currentBackend.decide(request: request, abortToken: effectiveDecideToken)
                for try await streamEvent in stream {
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        lateStreamDeltasRejectedCount += 1
                        transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        guard isStopBarrierCurrent(myStopBarrier), turnGeneration == generation else {
                            continue
                        }
                        publishProjection()
                        continue
                    }
                    if effectiveDecideToken.isAborted {
                        lateStreamDeltasRejectedCount += 1
                        transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                        break
                    }

                    switch streamEvent {
                    case .replyPreviewDelta(let delta):
                        if !delta.isEmpty {
                            transcriptStore.appendAssistantPreviewDelta(
                                delta,
                                turnID: stepTurnID,
                                modality: inputModality
                            )
                            publishProjection()
                        }

                    case .completed(let decision, let promptTokens):
                        completedDecision = decision
                        turnInspectorBuffer.updatePromptTokens(promptTokens, for: stepTurnID)
                        publishProjection()
                    }
                }
                if effectiveDecideToken.isAborted && !thinkingToken.isAborted {
                    transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                    await syncCaptureSamplingMode()
                    return
                }
                await refreshVertexProvenanceAfterDecideIfStillValid(
                    currentBackend: currentBackend,
                    currentSelection: currentSelection,
                    turnID: stepTurnID,
                    decideVertexEndpointID: stepVertexID,
                    activeCustomRuleCount: request.payload.activeCustomRules.count,
                    imageAttached: imageAttached,
                    thinkingToken: thinkingToken,
                    decideTokenAborted: effectiveDecideToken.isAborted,
                    expectedTurnGeneration: generation,
                    expectedStopBarrier: myStopBarrier
                )
                if effectiveDecideToken.isAborted && !thinkingToken.isAborted {
                    transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                    await syncCaptureSamplingMode()
                    return
                }
            } catch {
                if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if decideTokenAbortedAtExit {
                    transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                    await syncCaptureSamplingMode()
                    return
                }
                if error is CancellationError {
                    transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return
                }
                if (error as? ProviderError) != .cancelled {
                    await refreshVertexProvenanceAfterDecideIfStillValid(
                        currentBackend: currentBackend,
                        currentSelection: currentSelection,
                        turnID: stepTurnID,
                        decideVertexEndpointID: stepVertexID,
                        activeCustomRuleCount: request.payload.activeCustomRules.count,
                        imageAttached: imageAttached,
                        thinkingToken: thinkingToken,
                        decideTokenAborted: decideTokenAbortedAtExit,
                        expectedTurnGeneration: generation,
                        expectedStopBarrier: myStopBarrier
                    )
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }
                    if decideTokenAbortedAtExit
                        || !(stepVertexID.map { vertexSelectionRegistry.allowsVertexEndpoint($0) } ?? true) {
                        transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                        await syncCaptureSamplingMode()
                        return
                    }
                }
                if let providerError = error as? ProviderError {
                    await handleProviderError(
                        providerError,
                        turnID: stepTurnID,
                        expectedTurnGeneration: generation,
                        expectedStopBarrier: myStopBarrier,
                        abortToken: thinkingToken
                    )
                    return
                }
                transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.networkError)
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
                return
            }

            if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                await syncCaptureSamplingMode()
                return
            }
            if decideTokenAbortedAtExit
                || !(stepVertexID.map { vertexSelectionRegistry.allowsVertexEndpoint($0) } ?? true) {
                transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                await syncCaptureSamplingMode()
                return
            }

            guard let decision = completedDecision else {
                transcriptStore.discardVolatileAssistantPreview(turnID: stepTurnID)
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.targetAmbiguousOrStalled)
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
                return
            }

            // 7. Validate `StepDecision` & dispatch overlay presentation (`.annotate`) or motor (`.act`).
            let validation = Self.validateStepDecision(decision, against: snapshot)
            switch validation {
            case .nonMotorValid(let normalizedAnnotations):
                if decision.mode == .annotate,
                   let specs = normalizedAnnotations ?? decision.annotations,
                   !specs.isEmpty {
                    let myBridgeSeq = overlayBridgeSequence
                    overlayPresentationGeneration &+= 1
                    let myOverlayGen = overlayPresentationGeneration
                    let resolvedItems: [ResolvedAnnotationItem]
                    if let overlayBridge {
                        let presented = await overlayBridge.present(
                            annotations: specs,
                            against: snapshot,
                            appearanceMode: appearanceMode
                        )
                        if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                            if presented != nil && overlayBridgeSequence == myBridgeSeq && overlayPresentationGeneration == myOverlayGen {
                                if !activeAnnotations.isEmpty,
                                   let prior = lastCommittedAnnotationPayload,
                                   !prior.specs.isEmpty {
                                    let restored = await overlayBridge.present(
                                        annotations: prior.specs,
                                        against: prior.snapshot,
                                        appearanceMode: appearanceMode
                                    )
                                    if overlayBridgeSequence == myBridgeSeq && overlayPresentationGeneration == myOverlayGen,
                                       let restored {
                                        activeAnnotations = restored
                                        hasActiveOverlays = !restored.isEmpty
                                    }
                                } else {
                                    let idsToDismiss = Array(Set((presented ?? []).map(\.id) + activeAnnotations.map(\.id)))
                                    overlayPresentationGeneration &+= 1
                                    let clearOverlayGen = overlayPresentationGeneration
                                    await overlayBridge.dismissAnnotations(ids: idsToDismiss)
                                    if overlayBridgeSequence == myBridgeSeq && overlayPresentationGeneration == clearOverlayGen {
                                        activeAnnotations.removeAll()
                                        hasActiveOverlays = false
                                        lastCommittedAnnotationPayload = nil
                                    }
                                }
                            }
                            await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                            await syncCaptureSamplingMode()
                            return
                        }
                        if let presented {
                            resolvedItems = presented
                        } else {
                            resolvedItems = Self.resolveFallbackAnnotations(specs, against: snapshot)
                        }
                    } else {
                        resolvedItems = Self.resolveFallbackAnnotations(specs, against: snapshot)
                    }
                    if overlayBridgeSequence == myBridgeSeq && overlayPresentationGeneration == myOverlayGen {
                        activeAnnotations = resolvedItems
                        hasActiveOverlays = !resolvedItems.isEmpty
                        lastCommittedAnnotationPayload = resolvedItems.isEmpty ? nil : (specs: specs, snapshot: snapshot)
                    }
                }
                transcriptStore.recordFinalAssistantReply(
                    decision.replyText,
                    turnID: stepTurnID,
                    modality: inputModality
                )
                appendStepSummary(
                    "[\(decision.mode.rawValue)] \(TranscriptStore.conciseReplyText(from: decision.replyText, maxSentences: 1))"
                )
                pendingResumeUtterance = nil
                await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    return
                }
                launchVoiceModeTTSIfEligible(
                    replyText: decision.replyText,
                    abortToken: thinkingToken
                )
                publishProjection()
                return

            case .invalid:
                transcriptStore.recordFinalAssistantReply(
                    decision.replyText,
                    turnID: stepTurnID,
                    modality: inputModality
                )
                pendingVoiceLocaleSwitchOnListening = nil
                state = .paused(.targetAmbiguousOrStalled)
                await syncCaptureSamplingMode()
                guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                    return
                }
                publishProjection()
                return

            case .validAction(var action, let resolvedCandidate, let resolvedDragDestination):
                if action.kind == .activateApp {
                    let explicitBundle = action.parameters.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let candidateBundle = resolvedCandidate?.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let rawTargetApp = !explicitBundle.isEmpty ? explicitBundle : candidateBundle
                    let runningApps = runningAppResolver.runningRegularApplications()
                    guard let canonicalBundleID = Self.resolveRunningApplicationBundleIdentifier(
                        rawIdentifierOrName: rawTargetApp,
                        runningApplications: runningApps
                    ) else {
                        transcriptStore.recordFinalAssistantReply(
                            decision.replyText,
                            turnID: stepTurnID,
                            modality: inputModality
                        )
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = .paused(.targetAmbiguousOrStalled)
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }
                    action.parameters.bundleIdentifier = canonicalBundleID
                }

                transcriptStore.recordFinalAssistantReply(
                    decision.replyText,
                    turnID: stepTurnID,
                    modality: inputModality
                )
                publishProjection()

                // 8. Pre-action TCC check immediately before entering `.acting` / dispatching motor.
                let preActionPerm = permissionMonitor.preflightAction()
                refreshCachedPermissions()
                if case .denied(let deniedPerm) = preActionPerm {
                    pendingVoiceLocaleSwitchOnListening = nil
                    state = .paused(.permissionRevoked(deniedPerm))
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return
                }

                let actVertexRegistration = stepVertexID.map {
                    registerVertexProbeAbortToken(for: $0, parentToken: nil, isSessionActing: true)
                }
                defer {
                    if let stepVertexID, let actVertexRegistration {
                        unregisterVertexProbeAbortToken(for: stepVertexID, runID: actVertexRegistration.runID)
                    }
                }
                let isVertexActStillValid: () -> Bool = {
                    if let actVertexRegistration, actVertexRegistration.token.isAborted {
                        return false
                    }
                    if let stepVertexID, !self.vertexSelectionRegistry.allowsVertexEndpoint(stepVertexID) {
                        return false
                    }
                    return true
                }

                if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if !isVertexActStillValid() {
                    await syncCaptureSamplingMode()
                    return
                }

                let targetWindowID = resolvedCandidate?.windowID ?? snapshot.windowID
                let targetPID = resolvedCandidate?.pid ?? snapshot.frontmostPID
                let targetRectQuartzPt = Self.resolveActionTargetRectQuartzPt(
                    action: action,
                    resolvedCandidate: resolvedCandidate,
                    snapshot: snapshot
                )

                var preActionLumaGrid: LumaGrid64x36? = preActionLumaFromCapture
                if postActionVerifier != nil, preActionLumaGrid == nil, permissionMonitor.isGranted(.screenRecording) {
                    if let screenCapturer {
                        preActionLumaGrid = await screenCapturer.latestStreamLumaGrid()
                    } else if let multimodal = perception as? any MultimodalPerceptionCapturing {
                        let (_, sampledLuma) = await multimodal.captureVerificationDigestAndLuma(
                            epoch: snapshot.epoch,
                            targetWindowID: targetWindowID,
                            targetRectQuartzPt: targetRectQuartzPt
                        )
                        preActionLumaGrid = sampledLuma
                    }
                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }
                }
                if !isVertexActStillValid() {
                    await syncCaptureSamplingMode()
                    return
                }
                let preActionAXDigest = AXSnapshotDigest.compute(from: snapshot)

                abortController.setActingState(true)
                let actingToken = abortController.issueToken(isSessionActing: true)
                let effectiveActingToken = actVertexRegistration.map { actingToken.linked(with: $0.token) } ?? actingToken
                if actingToken.epoch != thinkingToken.epoch
                    || !isTurnStillValid(token: actingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    if turnGeneration == generation {
                        abortController.setActingState(false)
                    }
                    await drainPendingAbortEventsIfNeeded(targetEpoch: actingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if !isVertexActStillValid() {
                    if turnGeneration == generation {
                        abortController.setActingState(false)
                    }
                    await syncCaptureSamplingMode()
                    return
                }

                state = .acting
                await syncCaptureSamplingMode()
                if !isTurnStillValid(token: actingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    if turnGeneration == generation {
                        abortController.setActingState(false)
                    }
                    await drainPendingAbortEventsIfNeeded(targetEpoch: actingToken.currentGlobalEpoch)
                    await syncCaptureSamplingMode()
                    return
                }
                if !isVertexActStillValid() {
                    if turnGeneration == generation {
                        abortController.setActingState(false)
                    }
                    await syncCaptureSamplingMode()
                    return
                }
                launchVoiceModeTTSIfEligible(
                    replyText: decision.replyText,
                    abortToken: actingToken
                )
                publishProjection()

                // 9. Honour composer-typing motor hold without latching `.paused(.manualTakeover)`.
                if composerTypingState.holdsMotor {
                    await waitForComposerHoldRelease(
                        abortToken: effectiveActingToken,
                        generation: generation
                    )
                    if !isTurnStillValid(token: actingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        if turnGeneration == generation {
                            abortController.setActingState(false)
                        }
                        await drainPendingAbortEventsIfNeeded(targetEpoch: actingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }
                    if !isVertexActStillValid() {
                        if turnGeneration == generation {
                            abortController.setActingState(false)
                        }
                        await syncCaptureSamplingMode()
                        return
                    }
                    let postHoldPerm = permissionMonitor.preflightAction()
                    refreshCachedPermissions()
                    if case .denied(let deniedPerm) = postHoldPerm {
                        abortController.setActingState(false)
                        await stopAllTTSImmediately()
                        guard isTurnStillValid(token: actingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            await syncCaptureSamplingMode()
                            return
                        }
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = .paused(.permissionRevoked(deniedPerm))
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: actingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }
                }

                // 10. Execute motor step via `executeResolved` (`#eN`, `#oM`, or `.roiPoint`).
                if !isVertexActStillValid() {
                    if turnGeneration == generation {
                        abortController.setActingState(false)
                    }
                    await syncCaptureSamplingMode()
                    return
                }
                let targetContext = MotorTargetContext(
                    roiCrop: snapshot.roiCrop,
                    snapshotWindowID: targetWindowID,
                    snapshotWindowOwnerPID: targetPID,
                    snapshotWindowBoundsQuartzPt: snapshot.windowBoundsQuartzPt,
                    dragDestinationCandidate: resolvedDragDestination
                )
                stepCounter += 1
                let outcome = await motorExecutor.executeResolved(
                    action: action,
                    candidate: resolvedCandidate,
                    targetContext: targetContext,
                    snapshotEpoch: snapshot.epoch,
                    stepIndex: stepCounter,
                    speedProfile: actionSpeedProfile,
                    abortToken: effectiveActingToken
                )
                recordStalePostCorrectionMotorExecutionIfApplicable(
                    outcome: outcome,
                    tokenEpoch: actingToken.epoch
                )
                if turnGeneration == generation {
                    abortController.setActingState(false)
                }

                if !isTurnStillValid(token: actingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                    await drainPendingAbortEventsIfNeeded(targetEpoch: actingToken.currentGlobalEpoch)
                    if turnGeneration == generation,
                       isStopBarrierCurrent(myStopBarrier),
                       case .aborted(let explicitBranch?) = outcome,
                       lastObservedAbortEvent == nil {
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = explicitBranch.resultingSessionState
                        await syncCaptureSamplingMode()
                        guard turnGeneration == generation, isStopBarrierCurrent(myStopBarrier) else {
                            return
                        }
                        publishProjection()
                    } else {
                        await syncCaptureSamplingMode()
                    }
                    return
                }
                if !isVertexActStillValid() {
                    await syncCaptureSamplingMode()
                    return
                }

                switch outcome {
                case .executed(let record):
                    consecutivePreFireDriftDrops = 0
                    let targetLabel = Self.describeActionTarget(
                        action: action,
                        resolvedCandidate: resolvedCandidate
                    )

                    guard let verifier = postActionVerifier else {
                        appendStepSummary("[act:\(record.kind.rawValue)] \(targetLabel)")
                        pendingResumeUtterance = nil
                        await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                            await syncCaptureSamplingMode()
                            return
                        }
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }

                    // 11. Closed-loop Post-Action Verification (`S7`) & multi-step continuation.
                    let capturedPerception = self.perception
                    let capturedScreenCapturer = self.screenCapturer
                    let capturedPermissionMonitor = self.permissionMonitor
                    let capturedEpoch = snapshot.epoch
                    let capturedTargetWindowID = targetWindowID
                    let capturedTargetRect = targetRectQuartzPt

                    let verificationOutcome = await verifier.verifyPostAction(
                        preActionAXDigest: preActionAXDigest,
                        preActionLumaGrid: preActionLumaGrid,
                        targetPID: targetPID,
                        targetWindowID: targetWindowID,
                        targetRectQuartzPt: targetRectQuartzPt,
                        priorConsecutiveZeroDeltaStrikes: consecutiveZeroDeltaStrikes,
                        abortToken: thinkingToken,
                        samplePostState: {
                            if let multimodal = capturedPerception as? any MultimodalPerceptionCapturing,
                               capturedPermissionMonitor.isGranted(.screenRecording) {
                                return await multimodal.captureVerificationDigestAndLuma(
                                    epoch: capturedEpoch,
                                    targetWindowID: capturedTargetWindowID,
                                    targetRectQuartzPt: capturedTargetRect
                                )
                            }
                            let postSnapshot = await capturedPerception.captureSnapshot(epoch: capturedEpoch)
                            let postDigest = AXSnapshotDigest.compute(from: postSnapshot)
                            let postLuma: LumaGrid64x36?
                            if let capturedScreenCapturer,
                               capturedPermissionMonitor.isGranted(.screenRecording) {
                                postLuma = await capturedScreenCapturer.latestStreamLumaGrid()
                            } else {
                                postLuma = nil
                            }
                            return (postDigest, postLuma)
                        }
                    )

                    if !isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) {
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return
                    }

                    switch verificationOutcome {
                    case .aborted:
                        await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                        await syncCaptureSamplingMode()
                        return

                    case .stalledPauseAfterTwoStrikes:
                        appendStepSummary("[act-stalled:\(record.kind.rawValue)] \(targetLabel)")
                        pendingVoiceLocaleSwitchOnListening = nil
                        state = .paused(.targetAmbiguousOrStalled)
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return

                    case .zeroDeltaAttempt1RetryWithTightROI(let focusRect, _):
                        consecutiveZeroDeltaStrikes += 1
                        if consecutiveZeroDeltaStrikes >= 2 {
                            appendStepSummary("[act-stalled:\(record.kind.rawValue)] \(targetLabel)")
                            pendingVoiceLocaleSwitchOnListening = nil
                            state = .paused(.targetAmbiguousOrStalled)
                            await syncCaptureSamplingMode()
                            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                                return
                            }
                            publishProjection()
                            return
                        }
                        let resolvedFocusRect: CGRect
                        if !focusRect.isNull, !focusRect.isInfinite, focusRect.width > 0, focusRect.height > 0 {
                            resolvedFocusRect = focusRect
                        } else if let fallbackTargetRect = targetRectQuartzPt,
                                  fallbackTargetRect.width > 0,
                                  fallbackTargetRect.height > 0 {
                            resolvedFocusRect = fallbackTargetRect
                        } else if let winBounds = snapshot.windowBoundsQuartzPt,
                                  winBounds.width > 0,
                                  winBounds.height > 0 {
                            resolvedFocusRect = winBounds
                        } else {
                            resolvedFocusRect = CGRect(x: 0, y: 0, width: 512, height: 512)
                        }
                        retryTargetRectQuartzPt = resolvedFocusRect
                        currentTurnStepHistory.append(
                            "[current-turn act-retry:\(record.kind.rawValue)] \(targetLabel) (zero delta -> 512x512 ROI retry; unverified — MUST emit one retry act on target)"
                        )
                        appendStepSummary(
                            "[act-retry:\(record.kind.rawValue)] \(targetLabel) (zero delta -> 512x512 ROI retry)"
                        )
                        state = .thinking
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        stepTurnID = UUID()
                        continue

                    case .verifiedDelta:
                        consecutiveZeroDeltaStrikes = 0
                        retryTargetRectQuartzPt = nil
                        verifiedActStepsInTurn += 1
                        currentTurnStepHistory.append(
                            "[current-turn act:\(record.kind.rawValue)] \(targetLabel) (verified)"
                        )
                        appendStepSummary("[act:\(record.kind.rawValue)] \(targetLabel) (verified)")

                        // DESIGN.md §3.4 & M2_PLAN.md §3.6 #3: <= 12 verified steps per utterance;
                        // reaching 12 steps without `.done` concludes cleanly in resting state with reply.
                        if verifiedActStepsInTurn >= Self.maxStepsPerUtterance {
                            let summaryReply = Self.prefersJapaneseText(
                                for: userUtterance,
                                localeIdentifier: selectedSpeechLocale
                            )
                                ? "12ステップ実行しましたが完了状態に達しなかったため、一旦停止しました。"
                                : "Completed 12 verified steps without reaching done; stopping cleanly."
                            transcriptStore.recordFinalAssistantReply(
                                summaryReply,
                                turnID: UUID(),
                                modality: inputModality
                            )
                            pendingResumeUtterance = nil
                            await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
                            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                                await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                                await syncCaptureSamplingMode()
                                return
                            }
                            await syncCaptureSamplingMode()
                            guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                                return
                            }
                            publishProjection()
                            return
                        }

                        state = .thinking
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        stepTurnID = UUID()
                        continue
                    }

                case .droppedStaleEpochOrDrift:
                    // DESIGN.md §4.8 #1 & M2_PLAN.md §3.6 #1 (Q-M2-4): drop stale action without firing and
                    // re-observe fresh; cap consecutive pre-fire drift drops at 3 -> clean stop (never stalled banner).
                    consecutivePreFireDriftDrops += 1
                    let targetLabel = Self.describeActionTarget(
                        action: action,
                        resolvedCandidate: resolvedCandidate
                    )
                    if consecutivePreFireDriftDrops >= Self.maxConsecutivePreFireDriftDrops {
                        let driftSummary = Self.prefersJapaneseText(
                            for: userUtterance,
                            localeIdentifier: selectedSpeechLocale
                        )
                            ? "対象ウィンドウが移動し続けているため、クリックを中止しました。"
                            : "Target window kept moving across 3 observations; stopped cleanly without clicking."
                        transcriptStore.recordFinalAssistantReply(
                            driftSummary,
                            turnID: UUID(),
                            modality: inputModality
                        )
                        appendStepSummary("[drift-clean-stop] \(targetLabel)")
                        pendingResumeUtterance = nil
                        await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            await drainPendingAbortEventsIfNeeded(targetEpoch: thinkingToken.currentGlobalEpoch)
                            await syncCaptureSamplingMode()
                            return
                        }
                        await syncCaptureSamplingMode()
                        guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                            return
                        }
                        publishProjection()
                        return
                    }

                    currentTurnStepHistory.append(
                        "[current-turn drift-reobserve] \(targetLabel) (dropped before click — MUST emit fresh act on target)"
                    )
                    appendStepSummary("[drift-reobserve] \(targetLabel)")
                    state = .thinking
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    stepTurnID = UUID()
                    continue

                case .aborted(let branch):
                    pendingVoiceLocaleSwitchOnListening = nil
                    await stopAllTTSImmediately()
                    guard turnGeneration == generation, isStopBarrierCurrent(myStopBarrier) else {
                        await syncCaptureSamplingMode()
                        return
                    }
                    if let branch {
                        if branch.resultingSessionState == .stopped {
                            let detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
                            pendingResumeUtterance = nil
                            requiresFreshObservationOnResume = false
                            retireCurrentSpeechSession()
                            await clearSpeculativePreviewIfNeeded()
                            guard turnGeneration == generation, isStopBarrierCurrent(myStopBarrier) else {
                                await completeVoiceSessionTeardown(detachedVoiceSession)
                                await syncCaptureSamplingMode()
                                return
                            }
                            await completeVoiceSessionTeardown(detachedVoiceSession)
                            guard turnGeneration == generation, isStopBarrierCurrent(myStopBarrier) else {
                                await syncCaptureSamplingMode()
                                return
                            }
                        }
                        state = branch.resultingSessionState
                    } else {
                        let detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
                        state = .stopped
                        pendingResumeUtterance = nil
                        requiresFreshObservationOnResume = false
                        retireCurrentSpeechSession()
                        await clearSpeculativePreviewIfNeeded()
                        guard turnGeneration == generation, isStopBarrierCurrent(myStopBarrier) else {
                            await completeVoiceSessionTeardown(detachedVoiceSession)
                            await syncCaptureSamplingMode()
                            return
                        }
                        await completeVoiceSessionTeardown(detachedVoiceSession)
                        guard turnGeneration == generation, isStopBarrierCurrent(myStopBarrier) else {
                            await syncCaptureSamplingMode()
                            return
                        }
                    }
                    await syncCaptureSamplingMode()
                    guard turnGeneration == generation, isStopBarrierCurrent(myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return

                case .targetUnresolvable, .failed:
                    pendingVoiceLocaleSwitchOnListening = nil
                    state = .paused(.targetAmbiguousOrStalled)
                    await syncCaptureSamplingMode()
                    guard isTurnStillValid(token: thinkingToken, expectedTurnGeneration: generation, expectedStopBarrier: myStopBarrier) else {
                        return
                    }
                    publishProjection()
                    return
                }
            }
        }
    }

    // MARK: - Validation & Lifecycle Helpers

    private enum DecisionValidationResult {
        case nonMotorValid([AnnotationSpec]?)
        case validAction(ActionSpec, CandidateElement?, CandidateElement?)
        case invalid
    }

    private static func normalizeSnapshotCandidateID(
        _ rawID: String,
        in snapshot: ObservationSnapshot
    ) -> String {
        let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            return ""
        }
        // Preserve exact candidate matching for already-prefixed IDs; never invent IDs.
        if trimmedID.hasPrefix("#") {
            return trimmedID
        }
        if snapshot.candidate(withID: trimmedID) != nil {
            return trimmedID
        }
        let prefixedID = "#\(trimmedID)"
        if snapshot.candidate(withID: prefixedID) != nil {
            return prefixedID
        }
        return trimmedID
    }

    private static func resolveSnapshotCandidate(
        rawID: String,
        in snapshot: ObservationSnapshot
    ) -> CandidateElement? {
        let normalizedID = normalizeSnapshotCandidateID(rawID, in: snapshot)
        guard !normalizedID.isEmpty else {
            return nil
        }
        return snapshot.candidate(withID: normalizedID)
    }

    private static func validateStepDecision(
        _ decision: StepDecision,
        against snapshot: ObservationSnapshot
    ) -> DecisionValidationResult {
        switch decision.mode {
        case .done, .clarify:
            return .nonMotorValid(nil)

        case .annotate:
            guard let annotations = decision.annotations, !annotations.isEmpty else {
                return .invalid
            }
            var normalizedAnnotations: [AnnotationSpec] = []
            normalizedAnnotations.reserveCapacity(annotations.count)
            var seenAnnotationIDs: Set<String> = []
            seenAnnotationIDs.reserveCapacity(annotations.count)
            for var annotation in annotations {
                let trimmedID = annotation.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedID.isEmpty, seenAnnotationIDs.insert(trimmedID).inserted else {
                    return .invalid
                }
                annotation.id = trimmedID
                if let rawTargetID = annotation.targetCandidateID {
                    let normalizedID = normalizeSnapshotCandidateID(rawTargetID, in: snapshot)
                    if !normalizedID.isEmpty {
                        if let matched = snapshot.candidate(withID: normalizedID) {
                            annotation.targetCandidateID = matched.id
                        } else if annotation.normalizedRect == nil {
                            return .invalid
                        } else {
                            annotation.targetCandidateID = normalizedID
                        }
                    } else {
                        annotation.targetCandidateID = nil
                        if annotation.normalizedRect == nil {
                            let hasColorSwatchPayload = (annotation.shape == .colorSwatch)
                                && (annotation.colorHex?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                            if !hasColorSwatchPayload {
                                return .invalid
                            }
                        }
                    }
                } else if annotation.normalizedRect == nil {
                    let hasColorSwatchPayload = (annotation.shape == .colorSwatch)
                        && (annotation.colorHex?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    if !hasColorSwatchPayload {
                        return .invalid
                    }
                }
                normalizedAnnotations.append(annotation)
            }
            return .nonMotorValid(normalizedAnnotations)

        case .act:
            guard var action = decision.action else {
                return .invalid
            }

            var resolvedCandidate: CandidateElement?
            var resolvedDragDestination: CandidateElement?
            if let target = action.target {
                switch target {
                case .candidateID(let rawID):
                    guard let candidate = resolveSnapshotCandidate(rawID: rawID, in: snapshot) else {
                        return .invalid
                    }
                    resolvedCandidate = candidate
                    action.target = .candidateID(candidate.id)

                case .roiPoint(let cropID, let nx, let ny):
                    let trimmedCropID = cropID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard nx.isFinite,
                          ny.isFinite,
                          (0.0...1.0).contains(nx),
                          (0.0...1.0).contains(ny),
                          let roiCrop = snapshot.roiCrop,
                          roiCrop.cropID == trimmedCropID else {
                        return .invalid
                    }
                }
            }

            switch action.kind {
            case .click, .doubleClick, .rightClick:
                guard action.target != nil else {
                    return .invalid
                }

            case .setValue:
                guard action.target != nil, action.parameters.text != nil else {
                    return .invalid
                }

            case .typeText:
                guard action.parameters.text != nil else {
                    return .invalid
                }

            case .shortcut:
                let combo = action.parameters.keyCombo?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !combo.isEmpty else {
                    return .invalid
                }

            case .scroll:
                guard action.parameters.scrollDeltaXPt != nil || action.parameters.scrollDeltaYPt != nil else {
                    return .invalid
                }

            case .drag:
                guard action.target != nil else {
                    return .invalid
                }
                if let rawDragToID = action.parameters.dragToCandidateID {
                    let normalizedDragID = normalizeSnapshotCandidateID(rawDragToID, in: snapshot)
                    if !normalizedDragID.isEmpty {
                        guard let destination = snapshot.candidate(withID: normalizedDragID) else {
                            return .invalid
                        }
                        resolvedDragDestination = destination
                        action.parameters.dragToCandidateID = destination.id
                    } else {
                        action.parameters.dragToCandidateID = nil
                        if let dx = action.parameters.dragToNormalizedX,
                           let dy = action.parameters.dragToNormalizedY,
                           dx.isFinite,
                           dy.isFinite,
                           (0.0...1.0).contains(dx),
                           (0.0...1.0).contains(dy) {
                            // Valid normalized drag destination when dragToCandidateID is blank.
                        } else {
                            return .invalid
                        }
                    }
                } else if let dx = action.parameters.dragToNormalizedX,
                          let dy = action.parameters.dragToNormalizedY,
                          dx.isFinite,
                          dy.isFinite,
                          (0.0...1.0).contains(dx),
                          (0.0...1.0).contains(dy) {
                    // Valid normalized drag destination.
                } else {
                    return .invalid
                }

            case .activateApp:
                let explicitBundle = action.parameters.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let candidateBundle = resolvedCandidate?.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !explicitBundle.isEmpty || !candidateBundle.isEmpty else {
                    return .invalid
                }
            }

            return .validAction(action, resolvedCandidate, resolvedDragDestination)
        }
    }

    private static func describeActionTarget(
        action: ActionSpec,
        resolvedCandidate: CandidateElement?
    ) -> String {
        if action.kind == .activateApp,
           let bundle = action.parameters.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundle.isEmpty {
            return bundle
        }
        if let resolvedCandidate {
            let trimmedTitle = resolvedCandidate.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedTitle.isEmpty {
                let compactTitle = trimmedTitle.count > 32
                    ? String(trimmedTitle.prefix(32)) + "…"
                    : trimmedTitle
                return "\(resolvedCandidate.id) \"\(compactTitle)\""
            }
            return resolvedCandidate.id
        }
        if case .roiPoint(let cropID, let nx, let ny) = action.target {
            let nxText = String(format: "%.3f", nx)
            let nyText = String(format: "%.3f", ny)
            return "\(cropID)(\(nxText),\(nyText))"
        }
        return action.kind.rawValue
    }

    private static func resolveActionTargetRectQuartzPt(
        action: ActionSpec,
        resolvedCandidate: CandidateElement?,
        snapshot: ObservationSnapshot
    ) -> CGRect? {
        if let resolvedCandidate,
           resolvedCandidate.screenRectPt.width > 0,
           resolvedCandidate.screenRectPt.height > 0 {
            return resolvedCandidate.screenRectPt
        }
        if case .roiPoint(_, let nx, let ny) = action.target,
           let crop = snapshot.roiCrop {
            let center = crop.clampedQuartzPoint(normalizedX: nx, normalizedY: ny)
            return CGRect(x: center.x - 16.0, y: center.y - 16.0, width: 32.0, height: 32.0)
        }
        return snapshot.windowBoundsQuartzPt
    }

    private static func resolveFallbackAnnotations(
        _ specs: [AnnotationSpec],
        against snapshot: ObservationSnapshot
    ) -> [ResolvedAnnotationItem] {
        var resolved: [ResolvedAnnotationItem] = []
        resolved.reserveCapacity(specs.count)
        var placedDismissRects: [CGRect] = []
        let displayID = CGMainDisplayID()

        for (index, spec) in specs.enumerated() {
            let anchor: CGRect
            if let targetID = spec.targetCandidateID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !targetID.isEmpty,
               let candidate = resolveSnapshotCandidate(rawID: targetID, in: snapshot) {
                anchor = candidate.screenRectPt
            } else if let normRect = spec.normalizedRect {
                if let crop = snapshot.roiCrop {
                    anchor = crop.quartzRect(fromNormalizedRect: normRect)
                } else if let winBounds = snapshot.windowBoundsQuartzPt {
                    anchor = CGRect(
                        x: winBounds.origin.x + normRect.origin.x * winBounds.width,
                        y: winBounds.origin.y + normRect.origin.y * winBounds.height,
                        width: max(24.0, normRect.size.width * winBounds.width),
                        height: max(24.0, normRect.size.height * winBounds.height)
                    )
                } else {
                    anchor = CGRect(
                        x: normRect.origin.x * 1_440.0,
                        y: normRect.origin.y * 900.0,
                        width: max(24.0, normRect.size.width * 1_440.0),
                        height: max(24.0, normRect.size.height * 900.0)
                    )
                }
            } else if let winBounds = snapshot.windowBoundsQuartzPt {
                anchor = CGRect(
                    x: max(winBounds.minX + 16.0, winBounds.maxX - 180.0),
                    y: winBounds.minY + 16.0,
                    width: 160.0,
                    height: 56.0
                )
            } else {
                anchor = CGRect(x: 120.0 + CGFloat(index) * 80.0, y: 120.0, width: 96.0, height: 36.0)
            }

            let minSide = max(1.0, min(anchor.width, anchor.height))
            let pad = min(4.0, max(1.0, minSide * 0.08))
            let highlight = anchor.insetBy(dx: -pad, dy: -pad)

            var dismissRect = CGRect(
                x: highlight.minX - 12.0,
                y: highlight.minY - 12.0,
                width: ResolvedAnnotationItem.dismissBadgeSizePt.width,
                height: ResolvedAnnotationItem.dismissBadgeSizePt.height
            )
            var shiftAttempts = 0
            while placedDismissRects.contains(where: { !$0.intersection(dismissRect).isNull }) && shiftAttempts < 16 {
                dismissRect.origin.x += 26.0
                shiftAttempts += 1
            }
            placedDismissRects.append(dismissRect)

            let fgHex = spec.colorHex?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bgHex = spec.backgroundHex?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedFG = (fgHex?.isEmpty == false) ? fgHex! : "#38d9f5"
            let resolvedBG = (bgHex?.isEmpty == false) ? bgHex : nil
            let envelope = highlight.union(dismissRect)

            resolved.append(
                ResolvedAnnotationItem(
                    id: spec.id,
                    badgeNumber: index + 1,
                    spec: spec,
                    displayID: displayID,
                    anchorRectQuartzPt: anchor,
                    highlightRectQuartzPt: highlight,
                    visualEnvelopeQuartzPt: envelope,
                    dismissRectQuartzPt: dismissRect,
                    resolvedForegroundHex: resolvedFG,
                    resolvedBackgroundHex: resolvedBG
                )
            )
        }
        return resolved
    }

    private static func prefersJapaneseText(
        for utterance: String,
        localeIdentifier: String
    ) -> Bool {
        for scalar in utterance.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v) {
                return true
            }
        }
        return localeIdentifier.lowercased().hasPrefix("ja")
    }

    private func desiredCaptureSamplingMode() -> CaptureStreamSamplingMode {
        let desiredByState = CaptureStreamSamplingMode.resolve(for: state)
        if desiredByState == .activeTwoFPS && permissionMonitor.isGranted(.screenRecording) {
            return .activeTwoFPS
        }
        return .inactiveZeroFPS
    }

    private func invalidatePendingVoiceActivationIfDisallowedByCurrentState() {
        guard let pending = pendingVoiceActivationContext,
              pending.generation > pendingInvalidatedVoiceCancellationWatermark,
              !canStillTransitionVoiceActivationState(pending.stateGuard) else {
            return
        }
        let genToCancel = pending.generation
        if voiceActivationGeneration == genToCancel {
            _ = advanceVoiceActivationGeneration(invalidatingSelf: true)
            voiceListeningIntentActive = false
        }
        if let activeID = activeSpeechInputSessionID, activeID <= genToCancel {
            activeSpeechInputSessionID = nil
            activeVoiceSessionStopBarrier = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            speechListeningSessionEpoch &+= 1
        }
        pendingInvalidatedVoiceCancellationWatermark = genToCancel
        speechInput?.invalidateListeningSessionsSynchronously(upTo: genToCancel)
    }

    private func flushPendingInvalidatedVoiceCancellationIfNeeded() async {
        while pendingInvalidatedVoiceCancellationWatermark > lastFlushedInvalidatedVoiceCancellationWatermark {
            let targetWatermark = pendingInvalidatedVoiceCancellationWatermark
            if let speechInput {
                await speechInput.stopListening(cancellingSessionIDsUpTo: targetWatermark)
                if let current = lastUnstoppedSpeechInputSessionID, current <= targetWatermark {
                    lastUnstoppedSpeechInputSessionID = nil
                }
            }
            if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                activeAudioControllerLocale = nil
                await audioController.stopListening()
            }
            lastFlushedInvalidatedVoiceCancellationWatermark = max(
                lastFlushedInvalidatedVoiceCancellationWatermark,
                targetWatermark
            )
        }
    }

    private func syncCaptureSamplingMode() async {
        await flushPendingInvalidatedVoiceCancellationIfNeeded()
        let initialDesired = desiredCaptureSamplingMode()
        if initialDesired == lastAppliedSamplingMode && inFlightCaptureSamplingSyncCount == 0 {
            return
        }

        captureSamplingSyncGeneration &+= 1
        let mySyncGen = captureSamplingSyncGeneration
        inFlightCaptureSamplingSyncCount += 1
        defer { inFlightCaptureSamplingSyncCount -= 1 }

        while captureSamplingSyncGeneration == mySyncGen {
            let effectiveMode = desiredCaptureSamplingMode()
            lastAppliedSamplingMode = effectiveMode

            if let multimodal = perception as? any MultimodalPerceptionCapturing {
                await multimodal.setSamplingMode(effectiveMode)
                guard captureSamplingSyncGeneration == mySyncGen else { return }
            }
            if let screenCapturer {
                await screenCapturer.setSamplingMode(effectiveMode)
                guard captureSamplingSyncGeneration == mySyncGen else { return }
            }

            if desiredCaptureSamplingMode() == effectiveMode {
                break
            }
        }
    }

    private func refreshVertexProvenanceAfterDecideIfStillValid(
        currentBackend: any ModelBackend,
        currentSelection: SavedModelSelection,
        turnID: UUID,
        decideVertexEndpointID: UUID?,
        activeCustomRuleCount: Int,
        imageAttached: Bool,
        thinkingToken: AbortToken,
        decideTokenAborted: Bool,
        expectedTurnGeneration: UInt64,
        expectedStopBarrier: StopBarrierSnapshot
    ) async {
        guard case .geminiVertex = currentBackend.id,
              !decideTokenAborted,
              decideVertexEndpointID.map({ vertexSelectionRegistry.allowsVertexEndpoint($0) }) ?? true,
              isTurnStillValid(token: thinkingToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier) else {
            return
        }
        let postDecideRawBadge: ProvenanceBadge
        if let turnScoped = currentBackend as? any TurnScopedProvenanceProviding {
            postDecideRawBadge = await turnScoped.provenance(
                forTurnID: turnID,
                activeCustomRuleCount: activeCustomRuleCount,
                imageAttached: imageAttached
            )
        } else {
            postDecideRawBadge = await currentBackend.provenance(
                activeCustomRuleCount: activeCustomRuleCount,
                imageAttached: imageAttached
            )
        }
        guard decideVertexEndpointID.map({ vertexSelectionRegistry.allowsVertexEndpoint($0) }) ?? true,
              isTurnStillValid(token: thinkingToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier),
              !Self.backendsDiffer(currentBackend, backend),
              savedModelSelection == currentSelection,
              postDecideRawBadge != rawProvenanceBadge else {
            return
        }
        rawProvenanceBadge = postDecideRawBadge
        provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
            syncingBadgeWithLiveCustomInstructionCount(postDecideRawBadge),
            selection: currentSelection,
            endpoints: endpointConfigurations,
            imageAttached: imageAttached
        )
        publishProjection()
    }

    private func handleProviderError(
        _ error: ProviderError,
        turnID: UUID,
        expectedTurnGeneration: UInt64,
        expectedStopBarrier: StopBarrierSnapshot,
        abortToken: AbortToken
    ) async {
        transcriptStore.discardVolatileAssistantPreview(turnID: turnID)
        guard isTurnStillValid(token: abortToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier) else {
            await syncCaptureSamplingMode()
            return
        }
        switch error {
        case .cancelled:
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: abortToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier) else {
                return
            }
            publishProjection()

        case .quotaOrRateLimited(let retryAfterSeconds):
            await handleQuotaOrRateLimited(retryAfterSeconds: retryAfterSeconds)

        case .modelUnavailable(let reason):
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelUnavailable(reason))
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: abortToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier) else {
                return
            }
            publishProjection()

        case .authRequired:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.authRequired)
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: abortToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier) else {
                return
            }
            publishProjection()

        case .networkError, .crossOriginRedirectRefused:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.networkError)
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: abortToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier) else {
                return
            }
            publishProjection()

        case .invalidStructuredOutput:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.targetAmbiguousOrStalled)
            await syncCaptureSamplingMode()
            guard isTurnStillValid(token: abortToken, expectedTurnGeneration: expectedTurnGeneration, expectedStopBarrier: expectedStopBarrier) else {
                return
            }
            publishProjection()
        }
    }

    private struct VoiceActivationStateGuard: Sendable {
        let entryState: SessionState
        let entryTurnGeneration: UInt64
        let entryStateTransitionGeneration: UInt64
        let requiredPausedReasonToClear: PauseReason?
        let expectedModelSwitchSequence: UInt64?
        let expectedModelConfigRevision: UInt64?
        let expectedReadinessRefreshGeneration: UInt64?
        let expectedActiveOllamaLocalityRevision: UInt64?

        init(
            entryState: SessionState,
            entryTurnGeneration: UInt64,
            entryStateTransitionGeneration: UInt64,
            requiredPausedReasonToClear: PauseReason?,
            expectedModelSwitchSequence: UInt64? = nil,
            expectedModelConfigRevision: UInt64? = nil,
            expectedReadinessRefreshGeneration: UInt64? = nil,
            expectedActiveOllamaLocalityRevision: UInt64? = nil
        ) {
            self.entryState = entryState
            self.entryTurnGeneration = entryTurnGeneration
            self.entryStateTransitionGeneration = entryStateTransitionGeneration
            self.requiredPausedReasonToClear = requiredPausedReasonToClear
            self.expectedModelSwitchSequence = expectedModelSwitchSequence
            self.expectedModelConfigRevision = expectedModelConfigRevision
            self.expectedReadinessRefreshGeneration = expectedReadinessRefreshGeneration
            self.expectedActiveOllamaLocalityRevision = expectedActiveOllamaLocalityRevision
        }
    }

    private func canStillTransitionVoiceActivationState(
        _ stateGuard: VoiceActivationStateGuard?,
        forFailure: Bool = false
    ) -> Bool {
        guard let stateGuard else { return true }
        if let expectedSwitchSeq = stateGuard.expectedModelSwitchSequence,
           modelSwitchSequence != expectedSwitchSeq {
            return false
        }
        if let expectedConfigRev = stateGuard.expectedModelConfigRevision,
           modelConfigRevision != expectedConfigRev {
            return false
        }
        if let expectedRefreshGen = stateGuard.expectedReadinessRefreshGeneration,
           readinessRefreshGeneration != expectedRefreshGen {
            return false
        }
        if let expectedActiveLocalityRev = stateGuard.expectedActiveOllamaLocalityRevision {
            guard activeOllamaLocalityRevision == expectedActiveLocalityRev,
                  activeUnacknowledgedExternalOllamaLocality() == nil,
                  activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil else {
                return false
            }
        }
        if let requiredPausedReasonToClear = stateGuard.requiredPausedReasonToClear {
            return state == .paused(requiredPausedReasonToClear)
                && turnGeneration == stateGuard.entryTurnGeneration
                && stateTransitionGeneration == stateGuard.entryStateTransitionGeneration
        }
        if state.isPaused || state == .stopped {
            if state != stateGuard.entryState
                || turnGeneration != stateGuard.entryTurnGeneration
                || stateTransitionGeneration != stateGuard.entryStateTransitionGeneration {
                return false
            }
        }
        if forFailure && turnGeneration != stateGuard.entryTurnGeneration {
            return false
        }
        return true
    }

    @discardableResult
    private func advanceVoiceActivationGeneration(invalidatingSelf: Bool) -> UInt64 {
        let previousGen = voiceActivationGeneration
        voiceActivationGeneration &+= 1
        let newGen = voiceActivationGeneration
        let watermark = invalidatingSelf ? newGen : previousGen
        if watermark > 0 {
            speechInput?.invalidateListeningSessionsSynchronously(upTo: watermark)
        }
        return newGen
    }

    @discardableResult
    private func activateVoiceModality(
        isUserInitiated: Bool = false,
        expectedStopBarrier: StopBarrierSnapshot? = nil,
        requiredPausedReasonToClear: PauseReason? = nil
    ) async -> Bool {
        let myStopBarrier = expectedStopBarrier ?? currentStopBarrier()
        let stateGuard = VoiceActivationStateGuard(
            entryState: state,
            entryTurnGeneration: turnGeneration,
            entryStateTransitionGeneration: stateTransitionGeneration,
            requiredPausedReasonToClear: requiredPausedReasonToClear
        )
        let myActivationGen = advanceVoiceActivationGeneration(invalidatingSelf: isMicMuted)
        voiceListeningIntentActive = !isMicMuted
        activeSpeechInputSessionID = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        activeVoiceSessionStopBarrier = nil
        pendingVoiceLocaleSwitchOnListening = nil

        guard await ensureMicrophoneAuthorizedForVoiceActivation(
            isUserInitiated: isUserInitiated,
            expectedActivationGeneration: myActivationGen,
            expectedStopBarrier: myStopBarrier,
            stateGuard: stateGuard
        ) else {
            return false
        }
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return false
        }

        let activeSpeechAssets = effectiveSpeechAssets
        let supported = await activeSpeechAssets.supportedLocales()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return false
        }
        supportedSpeechLocales = supported

        let installed = await activeSpeechAssets.installedLocales()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
        guard canStillTransitionVoiceActivationState(stateGuard) else {
            if voiceActivationGeneration == myActivationGen {
                voiceListeningIntentActive = false
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            await syncCaptureSamplingMode()
            return false
        }
        installedSpeechLocales = installed

        guard SpeechReadinessProbe.containsLocale(selectedSpeechLocale, in: installedSpeechLocales) else {
            let missingLocale = selectedSpeechLocale
            let canWriteMissingPause = canStillTransitionVoiceActivationState(stateGuard, forFailure: true)
            voiceListeningIntentActive = false
            activeSpeechInputSessionID = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = nil
            if canWriteMissingPause {
                state = .paused(.speechAssetMissing(localeIdentifier: missingLocale))
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier
            )
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            await syncCaptureSamplingMode()
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            if canWriteMissingPause {
                publishProjection()
            }
            return false
        }

        if isMicMuted {
            speechInput?.invalidateListeningSessionsSynchronously(upTo: myActivationGen)
            retireCurrentSpeechSession()
            await clearSpeculativePreviewIfNeeded()
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            if let speechInput {
                await speechInput.setMicrophoneMuted(true)
                guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
                await speechInput.stopListening(cancellingSessionIDsUpTo: myActivationGen)
                if voiceActivationGeneration == myActivationGen {
                    lastUnstoppedSpeechInputSessionID = nil
                }
                guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            }
            await audioController.setMicrophoneMuted(true)
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            await audioController.stopListening()
            guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
            guard canStillTransitionVoiceActivationState(stateGuard) else {
                await syncCaptureSamplingMode()
                return false
            }
            desiredModalityAfterPermissionGrant = nil
            inputModality = .voice
            if state != .thinking && state != .acting {
                state = .muted
            }
        } else {
            let startedLocale = selectedSpeechLocale
            pendingVoiceActivationContext = (
                generation: myActivationGen,
                stopBarrier: myStopBarrier,
                stateGuard: stateGuard,
                targetLocale: SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale)
            )
            defer {
                if pendingVoiceActivationContext?.generation == myActivationGen {
                    pendingVoiceActivationContext = nil
                }
            }
            guard await startSpeechInputListeningFailClosed(
                localeIdentifier: startedLocale,
                expectedActivationGeneration: myActivationGen,
                expectedStopBarrier: myStopBarrier,
                stateGuard: stateGuard
            ) else {
                return false
            }
            guard activeSpeechInputSessionID == myActivationGen,
                  activeSpeechInputSessionReady,
                  voiceActivationGeneration == myActivationGen,
                  voiceListeningIntentActive,
                  isStopBarrierCurrent(myStopBarrier) else {
                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                return false
            }
            guard canStillTransitionVoiceActivationState(stateGuard) else {
                if voiceActivationGeneration == myActivationGen {
                    voiceListeningIntentActive = false
                }
                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
                if correctedPhantomListening {
                    state = restingStateForCurrentModality()
                }
                await syncCaptureSamplingMode()
                if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                    publishProjection()
                }
                return false
            }
            await audioController.setMicrophoneMuted(false)
            guard activeSpeechInputSessionID == myActivationGen,
                  activeSpeechInputSessionReady,
                  voiceActivationGeneration == myActivationGen,
                  voiceListeningIntentActive,
                  isStopBarrierCurrent(myStopBarrier) else {
                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                return false
            }
            guard canStillTransitionVoiceActivationState(stateGuard) else {
                if voiceActivationGeneration == myActivationGen {
                    voiceListeningIntentActive = false
                }
                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
                if correctedPhantomListening {
                    state = restingStateForCurrentModality()
                }
                await syncCaptureSamplingMode()
                if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                    publishProjection()
                }
                return false
            }
            await audioController.startListening(localeIdentifier: startedLocale)
            guard activeSpeechInputSessionID == myActivationGen,
                  activeSpeechInputSessionReady,
                  voiceActivationGeneration == myActivationGen,
                  voiceListeningIntentActive,
                  isStopBarrierCurrent(myStopBarrier) else {
                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                return false
            }
            guard canStillTransitionVoiceActivationState(stateGuard) else {
                if voiceActivationGeneration == myActivationGen {
                    voiceListeningIntentActive = false
                }
                await cleanupStaleVoiceActivation(expectedGeneration: myActivationGen)
                let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
                if correctedPhantomListening {
                    state = restingStateForCurrentModality()
                }
                await syncCaptureSamplingMode()
                if correctedPhantomListening && voiceActivationGeneration == myActivationGen && isStopBarrierCurrent(myStopBarrier) {
                    publishProjection()
                }
                return false
            }
            activeAudioControllerLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale)
            desiredModalityAfterPermissionGrant = nil
            inputModality = .voice
            if state != .thinking && state != .acting {
                state = .listening
            }
            if pendingVoiceActivationContext?.generation == myActivationGen {
                pendingVoiceActivationContext = nil
            }
            if SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale)
                != SpeechReadinessProbe.canonicalLocaleIdentifier(startedLocale) {
                activeSpeechInputSessionRequiresLocaleReconcile = true
                if state == .listening && !hasActiveLiveVoiceUtterance {
                    pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
                    await applyPendingVoiceLocaleSwitchIfIdleListening()
                    return state == .listening || state == .muted
                } else {
                    pendingVoiceLocaleSwitchOnListening = selectedSpeechLocale
                }
            }
        }
        await syncCaptureSamplingMode()
        guard voiceActivationGeneration == myActivationGen, isStopBarrierCurrent(myStopBarrier) else { return false }
        publishProjection()
        return true
    }

    private func performExplicitStop(branch: AbortTriggerBranch) async -> ExplicitStopOutcome {
        lastExplicitStopPostDrainObservation = nil
        let preStopExplicitStopGen = explicitStopGeneration
        bumpExplicitStopGeneration()
        let myExplicitStopGen = explicitStopGeneration
        inFlightExplicitStopGenerations.insert(myExplicitStopGen)
        var ownHardStopTracking: (id: UUID, epoch: UInt64)? = nil
        defer {
            inFlightExplicitStopGenerations.remove(myExplicitStopGen)
            if let tracking = ownHardStopTracking {
                inFlightHardStopAbortEpochs.removeValue(forKey: tracking.id)
                lastCompletedHardStopAbortEpoch = max(lastCompletedHardStopAbortEpoch, tracking.epoch)
            }
        }
        let hadPendingVoiceActivationAtEntry = (pendingVoiceActivationContext != nil)
        if branch == .ownSurfaceHUDStop,
           state == .stopped,
           !voiceListeningIntentActive,
           activeSpeechInputSessionID == nil,
           pendingVoiceActivationContext == nil,
           let previous = lastObservedAbortEvent,
           previous.branch == .ownSurfaceHUDStop,
           previous.newEpoch == abortController.latestExternalAbortEpoch(),
           MonotonicTime.elapsedMilliseconds(
               from: previous.cutoffCompletedAtContinuousTicks,
               to: nowTicksProvider()
           ) < 250.0 {
            // Deduplicate trailing AppKit/SwiftUI Stop button echo when AbortController's real-time tap
            // already executed the M5a cutoff for the same physical HUD Stop click.
            _ = await drainPendingAbortEventsIfNeeded(
                targetEpoch: previous.newEpoch,
                ignoreExplicitStopGen: myExplicitStopGen,
                waitForExplicitStops: false
            )
            if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                if let unstoppedID = lastUnstoppedSpeechInputSessionID {
                    await speechInput?.stopListening(cancellingSessionIDsUpTo: unstoppedID)
                    if let current = lastUnstoppedSpeechInputSessionID, current <= unstoppedID {
                        lastUnstoppedSpeechInputSessionID = nil
                    }
                }
                if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                    activeAudioControllerLocale = nil
                    await audioController.stopListening()
                }
            }
            let outcome = ExplicitStopOutcome(
                preStopExplicitStopGen: preStopExplicitStopGen,
                ownExplicitStopGen: myExplicitStopGen,
                preStopHardStopEpoch: abortController.latestHardStopAbortEpoch(),
                ownCreatedHardStopEpoch: nil
            )
            await syncCaptureSamplingMode()
            publishProjection()
            return outcome
        }

        var detachedVoiceSession = beginVoiceSessionTeardownSynchronously()

        // Synchronously commit stop state & turn invalidation BEFORE any await (including abort drain
        // and releasing composer motor hold) so concurrent tasks immediately observe stopped state.
        // Do NOT call abortController.setActingState(false) here (R9-B1): only expire/unfreeze via
        // triggerExplicitStop(branch:) so MotorFreezeGate never lifts before the epoch bumps.
        let preDrainObservedEpoch = lastObservedAbortEvent?.newEpoch ?? 0
        let targetState: SessionState = (branch == .nonSkydiveTakeover) ? .paused(.manualTakeover) : .stopped
        state = targetState
        turnGeneration &+= 1
        pendingResumeUtterance = nil
        requiresFreshObservationOnResume = false
        desiredModalityAfterPermissionGrant = nil
        let outgoingBackend = backend

        var drainCompleted = true
        var didDrainNewExternalAbort = false
        let liveExternalEpoch = abortController.latestExternalAbortEpoch()
        let liveHardStopEpoch = abortController.latestHardStopAbortEpoch()
        if liveExternalEpoch > lastHandledAbortEpoch
            || liveHardStopEpoch > lastHandledHardStopAbortEpoch {
            drainCompleted = await drainPendingAbortEventsIfNeeded(
                targetEpoch: max(liveExternalEpoch, liveHardStopEpoch),
                ignoreExplicitStopGen: myExplicitStopGen,
                waitForExplicitStops: false
            )
            didDrainNewExternalAbort = (lastObservedAbortEvent?.newEpoch ?? 0) > preDrainObservedEpoch
        }
        if didDrainNewExternalAbort,
           branch == .ownSurfaceHUDStop,
           state == .stopped,
           !voiceListeningIntentActive,
           activeSpeechInputSessionID == nil,
           !hadPendingVoiceActivationAtEntry,
           pendingVoiceActivationContext == nil,
           let previous = lastObservedAbortEvent,
           previous.branch == .ownSurfaceHUDStop,
           previous.newEpoch == abortController.latestExternalAbortEpoch(),
           MonotonicTime.elapsedMilliseconds(
               from: previous.cutoffCompletedAtContinuousTicks,
               to: nowTicksProvider()
           ) < 250.0 {
            lastExplicitStopPostDrainObservation = ExplicitStopPostDrainObservation(
                drainCompleted: drainCompleted,
                didDrainNewExternalAbort: didDrainNewExternalAbort,
                deduplicatedAtCheck2: true
            )
            _ = await drainPendingAbortEventsIfNeeded(
                targetEpoch: previous.newEpoch,
                ignoreExplicitStopGen: myExplicitStopGen,
                waitForExplicitStops: false
            )
            if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                if let unstoppedID = lastUnstoppedSpeechInputSessionID {
                    await speechInput?.stopListening(cancellingSessionIDsUpTo: unstoppedID)
                    if let current = lastUnstoppedSpeechInputSessionID, current <= unstoppedID {
                        lastUnstoppedSpeechInputSessionID = nil
                    }
                }
                if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                    activeAudioControllerLocale = nil
                    await audioController.stopListening()
                }
            }
            let outcome = ExplicitStopOutcome(
                preStopExplicitStopGen: preStopExplicitStopGen,
                ownExplicitStopGen: myExplicitStopGen,
                preStopHardStopEpoch: abortController.latestHardStopAbortEpoch(),
                ownCreatedHardStopEpoch: nil
            )
            await syncCaptureSamplingMode()
            publishProjection()
            return outcome
        }
        lastExplicitStopPostDrainObservation = ExplicitStopPostDrainObservation(
            drainCompleted: drainCompleted,
            didDrainNewExternalAbort: didDrainNewExternalAbort,
            deduplicatedAtCheck2: false
        )

        // Fire hard local cutoff and complete synchronous invalidation BEFORE releasing composer hold
        // so every active AbortToken already reads isAborted == true when hold lifts.
        if voiceListeningIntentActive || activeSpeechInputSessionID != nil {
            detachedVoiceSession = beginVoiceSessionTeardownSynchronously()
        }
        let cutoffResult = abortController.triggerExplicitStopWithPreEpoch(branch: branch)
        let preStopHardStopEpoch = cutoffResult.previousHardStopAbortEpoch
        let event = cutoffResult.event
        let ownCreatedHardStopEpoch: UInt64? = (event.resultingSessionState == .stopped) ? event.newEpoch : nil
        let outcome = ExplicitStopOutcome(
            preStopExplicitStopGen: preStopExplicitStopGen,
            ownExplicitStopGen: myExplicitStopGen,
            preStopHardStopEpoch: preStopHardStopEpoch,
            ownCreatedHardStopEpoch: ownCreatedHardStopEpoch
        )
        if event.resultingSessionState == .stopped {
            let trackingID = UUID()
            inFlightHardStopAbortEpochs[trackingID] = event.newEpoch
            ownHardStopTracking = (id: trackingID, epoch: event.newEpoch)
            lastHandledHardStopAbortEpoch = max(lastHandledHardStopAbortEpoch, event.newEpoch)
        }
        lastHandledAbortEpoch = max(lastHandledAbortEpoch, event.newEpoch)
        advancePastContiguousReceivedIgnoredLegacyEpochs()
        lastObservedAbortEvent = event
        abortController.setActingState(false)
        state = event.resultingSessionState
        turnGeneration &+= 1
        let hadComposerHold = composerTypingState.holdsMotor
        composerTypingState = .inactive
        resumeAllComposerHoldWaiters()
        discardAllUnfinalizedAssistantPreviews()
        retireCurrentSpeechSession()
        spawnBackendCancellation(for: outgoingBackend)

        if hadComposerHold {
            await motorExecutor.setComposerMotorHold(false)
        }
        await clearSpeculativePreviewIfNeeded()

        await completeVoiceSessionTeardown(detachedVoiceSession)
        await stopAllTTSImmediately()

        await syncCaptureSamplingMode()
        publishProjection()
        return outcome
    }

    private func recheckBackendReadiness(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        if let prepared = await recheckBackendReadinessReturningPreparedTurn(expectedStopBarrier: expectedStopBarrier) {
            await runPreparedTurn(prepared)
        }
    }

    private func recheckBackendReadinessReturningPreparedTurn(
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async -> PreparedCoordinatorTurn? {
        let myStopBarrier = expectedStopBarrier ?? currentStopBarrier()
        let entryTurnGeneration = turnGeneration
        let entryStateTransitionGeneration = stateTransitionGeneration
        let entryPausedReason: PauseReason? = {
            if case .paused(let r) = state {
                return r
            }
            return nil
        }()
        let entryStateStillCurrent: () -> Bool = {
            guard self.isStopBarrierCurrent(myStopBarrier),
                  self.turnGeneration == entryTurnGeneration,
                  self.stateTransitionGeneration == entryStateTransitionGeneration else {
                return false
            }
            if let entryPausedReason, self.state != .paused(entryPausedReason) {
                return false
            }
            return true
        }
        let evaluated = await evaluateSystemReadiness()
        let evaluatedReadinessStillCurrent: () -> Bool = {
            entryStateStillCurrent()
                && evaluated.refreshGeneration == self.readinessRefreshGeneration
                && evaluated.evaluatedModelSwitchSequence == self.modelSwitchSequence
                && evaluated.evaluatedModelConfigRevision == self.modelConfigRevision
                && evaluated.evaluatedBackendInstanceGeneration == self.backendInstanceGeneration
        }
        guard entryStateStillCurrent() else {
            if isStopBarrierCurrent(myStopBarrier) {
                await adoptFresherSameRouteOllamaLocalitiesFromSupersededReadiness(
                    evaluated,
                    shouldPublish: false,
                    expectedStopBarrier: myStopBarrier
                )
            }
            return nil
        }
        let applyResult = await applyEvaluatedSystemReadiness(
            evaluated,
            shouldPublish: false,
            expectedStopBarrier: myStopBarrier
        )
        guard applyResult.applied else {
            return nil
        }
        let postApplyActiveOllamaLocalityRevision = activeOllamaLocalityRevision
        guard evaluatedReadinessStillCurrent() else { return nil }
        if shouldFailClosedForUnloadedPersistedConfiguration(selection: savedModelSelection) {
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelChanged)
            requiresFreshObservationOnResume = true
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        }
        let snapshot = evaluated.snapshot
        switch effectiveReadinessWithLiveExternalOllamaGate(
            snapshot.backendReadiness,
            underlyingDiagnostic: snapshot.activeOllamaGate?.underlyingBackendReadiness,
            updateUnderlyingDiagnostic: applyResult.activeLocalityAccepted,
            isStructuralRouteMismatch: snapshot.activeOllamaGate?.isRouteMismatch == true || snapshot.activeOllamaGate == nil
        ) {
        case .ready:
            var pendingFreshObservationSnapshot: ObservationSnapshot? = nil
            var shouldClearFreshObservationFlag = false
            if pendingResumeUtterance == nil && requiresFreshObservationOnResume {
                if permissionMonitor.preflightCapture(requiresScreenRecording: false).isGranted {
                    snapshotEpochCounter &+= 1
                    let freshEpoch = snapshotEpochCounter
                    let freshSnapshot = await perception.captureSnapshot(epoch: freshEpoch)
                    guard evaluatedReadinessStillCurrent(),
                          activeOllamaLocalityRevision == postApplyActiveOllamaLocalityRevision,
                          activeUnacknowledgedExternalOllamaLocality() == nil,
                          activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil else {
                        return nil
                    }
                    pendingFreshObservationSnapshot = freshSnapshot
                    shouldClearFreshObservationFlag = true
                }
            }
            guard await ensureLiveVoiceSessionForResume(
                expectedStopBarrier: myStopBarrier,
                expectedTurnGeneration: entryTurnGeneration,
                expectedStateTransitionGeneration: entryStateTransitionGeneration,
                requiredPausedReasonToClear: entryPausedReason,
                expectedModelSwitchSequence: evaluated.evaluatedModelSwitchSequence,
                expectedModelConfigRevision: evaluated.evaluatedModelConfigRevision,
                expectedReadinessRefreshGeneration: evaluated.refreshGeneration,
                expectedActiveOllamaLocalityRevision: postApplyActiveOllamaLocalityRevision
            ) else {
                return nil
            }
            guard evaluatedReadinessStillCurrent(),
                  activeOllamaLocalityRevision == postApplyActiveOllamaLocalityRevision,
                  activeUnacknowledgedExternalOllamaLocality() == nil,
                  activeUnacknowledgedBackendIndependentExternalOllamaLocality() == nil else {
                return nil
            }
            if let freshSnapshot = pendingFreshObservationSnapshot {
                latestObservationSnapshot = freshSnapshot
            }
            if shouldClearFreshObservationFlag {
                requiresFreshObservationOnResume = false
            }
            return await resumePendingUtteranceOrEnterRestingStateReturningPreparedTurn(expectedStopBarrier: myStopBarrier)
        case .unavailable(let reason):
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelUnavailable(reason))
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        case .authRequired:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.authRequired)
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        case .quotaOrRateLimited:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.quotaOrRateLimited)
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        case .networkError:
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.networkError)
            let writtenStateGen = stateTransitionGeneration
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        case .requiresExternalRouteAcknowledgement(let locality):
            rawProvenanceBadge = syncingBadgeWithLiveCustomInstructionCount(rawProvenanceBadge)
            let enrichedBadge = enrichProvenanceBadgeWithMergedLocality(
                rawProvenanceBadge,
                selection: savedModelSelection,
                endpoints: endpointConfigurations,
                imageAttached: false
            )
            provenanceBadge = Self.applyingExternalRouteWarning(enrichedBadge, locality: locality)
            pendingVoiceLocaleSwitchOnListening = nil
            state = .paused(.modelChanged)
            let writtenStateGen = stateTransitionGeneration
            requiresFreshObservationOnResume = true
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier),
                  turnGeneration == entryTurnGeneration,
                  stateTransitionGeneration == writtenStateGen else {
                return nil
            }
            publishProjection()
            return nil
        }
    }

    private func resumePendingUtteranceOrEnterRestingState(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        if let prepared = await resumePendingUtteranceOrEnterRestingStateReturningPreparedTurn(expectedStopBarrier: expectedStopBarrier) {
            await runPreparedTurn(prepared)
        }
    }

    private func resumePendingUtteranceOrEnterRestingStateReturningPreparedTurn(
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async -> PreparedCoordinatorTurn? {
        let myStopBarrier = expectedStopBarrier ?? currentStopBarrier()
        guard isStopBarrierCurrent(myStopBarrier) else { return nil }
        if let utterance = pendingResumeUtterance {
            turnGeneration &+= 1
            let generation = turnGeneration
            let turnID = UUID()
            publishProjection()
            return PreparedCoordinatorTurn(
                userUtterance: utterance,
                turnID: turnID,
                generation: generation,
                expectedStopBarrier: myStopBarrier
            )
        }

        await enterRestingStateForCurrentModality(expectedStopBarrier: myStopBarrier)
        guard isStopBarrierCurrent(myStopBarrier) else { return nil }
        await syncCaptureSamplingMode()
        guard isStopBarrierCurrent(myStopBarrier) else { return nil }
        publishProjection()
        return nil
    }

    private func restingStateForCurrentModality() -> SessionState {
        switch inputModality {
        case .text:
            return .idle
        case .voice:
            guard !isMicMuted,
                  voiceListeningIntentActive,
                  activeSpeechInputSessionID != nil,
                  activeSpeechInputSessionReady,
                  pendingVoiceActivationContext == nil,
                  let sessionBarrier = activeVoiceSessionStopBarrier,
                  isStopBarrierCurrent(sessionBarrier) else {
                return .muted
            }
            return .listening
        }
    }

    private func applyPendingVoiceLocaleSwitchIfIdleListening() async {
        guard state == .listening,
              inputModality == .voice,
              !isMicMuted,
              voiceListeningIntentActive,
              !hasActiveLiveVoiceUtterance else {
            return
        }
        if let pendingLocale = pendingVoiceLocaleSwitchOnListening {
            pendingVoiceLocaleSwitchOnListening = nil
            if SpeechReadinessProbe.canonicalLocaleIdentifier(pendingLocale)
                == SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale) {
                await setSelectedSpeechLocale(pendingLocale)
                return
            }
        }
        if activeSpeechInputSessionRequiresLocaleReconcile,
           let activeLocale = activeSpeechInputSessionLocale,
           (SpeechReadinessProbe.canonicalLocaleIdentifier(activeLocale)
               != SpeechReadinessProbe.canonicalLocaleIdentifier(selectedSpeechLocale)
            || !SpeechReadinessProbe.containsLocale(selectedSpeechLocale, in: installedSpeechLocales)) {
            await setSelectedSpeechLocale(selectedSpeechLocale)
        }
    }

    private func enterRestingStateForCurrentModality(expectedStopBarrier: StopBarrierSnapshot? = nil) async {
        let myStopBarrier = expectedStopBarrier ?? currentStopBarrier()
        guard isStopBarrierCurrent(myStopBarrier) else { return }
        state = restingStateForCurrentModality()
        await applyPendingVoiceLocaleSwitchIfIdleListening()
    }

    private func silentBumpAbortEpoch() {
        let internalEpoch = abortController.bumpEpochSilently()
        if abortController.broadcastsOnSilentEpochBump {
            ignoredInternalAbortEpochs.insert(internalEpoch)
        }
    }

    private static func backendObjectIdentifier(_ targetBackend: any ModelBackend) -> ObjectIdentifier? {
        guard type(of: targetBackend) is AnyClass else {
            return nil
        }
        return ObjectIdentifier(targetBackend as AnyObject)
    }

    @discardableResult
    private func spawnBackendCancellation(for targetBackend: any ModelBackend) -> Task<Void, Never> {
        let taskID = UUID()
        let targetBackendID = targetBackend.id
        let targetObjectIdentifier = Self.backendObjectIdentifier(targetBackend)
        let weakSelf = WeakSendableBox(self)
        let task = Task {
            await targetBackend.cancelActiveTurn()
            if let coordinator = weakSelf.value {
                await coordinator.removeCompletedCancellationTask(id: taskID)
            }
        }
        pendingBackendCancellations[taskID] = PendingBackendCancellation(
            id: taskID,
            targetBackendID: targetBackendID,
            targetObjectIdentifier: targetObjectIdentifier,
            task: task
        )
        return task
    }

    private func awaitPendingBackendCancellations(for targetBackend: any ModelBackend) async {
        let targetBackendID = targetBackend.id
        let targetObjectIdentifier = Self.backendObjectIdentifier(targetBackend)
        while true {
            let matching = pendingBackendCancellations.values.filter { entry in
                if let targetObjectIdentifier, let entryObjectIdentifier = entry.targetObjectIdentifier {
                    return entryObjectIdentifier == targetObjectIdentifier
                }
                return entry.targetBackendID == targetBackendID
            }
            guard !matching.isEmpty else {
                return
            }
            for entry in matching {
                await entry.task.value
            }
        }
    }

    private func removeCompletedCancellationTask(id: UUID) {
        pendingBackendCancellations.removeValue(forKey: id)
    }

    private func waitForComposerHoldRelease(
        abortToken: AbortToken,
        generation: UInt64
    ) async {
        while composerTypingState.holdsMotor && !abortToken.isAborted && turnGeneration == generation {
            let waiterID = UUID()
            let weakSelf = WeakSendableBox(self)
            let cancelAbort = abortToken.onAbortCancellable {
                guard let coordinator = weakSelf.value else {
                    return
                }
                Task {
                    await coordinator.resumeComposerHoldWaiter(id: waiterID)
                }
            }
            defer { cancelAbort() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if !self.composerTypingState.holdsMotor
                        || abortToken.isAborted
                        || self.turnGeneration != generation
                        || Task.isCancelled {
                        continuation.resume()
                    } else {
                        self.composerHoldWaiters[waiterID] = continuation
                    }
                }
            } onCancel: {
                guard let coordinator = weakSelf.value else {
                    return
                }
                Task {
                    await coordinator.resumeComposerHoldWaiter(id: waiterID)
                }
            }
        }
    }

    private func resumeComposerHoldWaiter(id: UUID) {
        if let waiter = composerHoldWaiters.removeValue(forKey: id) {
            waiter.resume()
        }
    }

    private func resumeAllComposerHoldWaiters() {
        let waiters = Array(composerHoldWaiters.values)
        composerHoldWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    @discardableResult
    private func drainPendingAbortEventsIfNeeded(
        targetEpoch: UInt64,
        ignoreExplicitStopGen: UInt64? = nil,
        waitForExplicitStops: Bool = true
    ) async -> Bool {
        var effectiveExternalTarget = min(targetEpoch, abortController.latestExternalAbortEpoch())
        while effectiveExternalTarget > lastHandledAbortEpoch && ignoredInternalAbortEpochs.contains(effectiveExternalTarget) {
            effectiveExternalTarget -= 1
        }
        let effectiveHardStopTarget = min(targetEpoch, abortController.latestHardStopAbortEpoch())
        let needsDrain: () -> Bool = {
            if self.lastHandledAbortEpoch < effectiveExternalTarget {
                return true
            }
            if effectiveHardStopTarget > 0 {
                if self.lastHandledHardStopAbortEpoch < effectiveHardStopTarget
                    || self.lastCompletedHardStopAbortEpoch < effectiveHardStopTarget
                    || self.inFlightHardStopAbortEpochs.values.contains(where: { $0 <= effectiveHardStopTarget }) {
                    return true
                }
            }
            if waitForExplicitStops,
               self.inFlightExplicitStopGenerations.contains(where: { $0 != ignoreExplicitStopGen }) {
                return true
            }
            return false
        }
        guard needsDrain() else {
            return true
        }
        for _ in 0..<8 {
            if !needsDrain() {
                return true
            }
            await Task.yield()
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: abortDrainTimeoutDuration)
        while needsDrain() && clock.now < deadline {
            try? await clock.sleep(for: .milliseconds(1), tolerance: .zero)
        }
        return !needsDrain()
    }

    private func discardAllUnfinalizedAssistantPreviews() {
        let volatileTurnIDs = Set(
            transcriptStore.entries
                .filter { $0.role == .assistant && !$0.isFinal }
                .compactMap(\.turnID)
        )
        for turnID in volatileTurnIDs {
            transcriptStore.discardVolatileAssistantPreview(turnID: turnID)
        }
    }

    private func appendStepSummary(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        stepHistorySummary.append(trimmed)
        if stepHistorySummary.count > 3 {
            stepHistorySummary.removeFirst(stepHistorySummary.count - 3)
        }
    }

    // MARK: - M3 Voice, Speculative Speech, Local TTS, Microphone TCC & Custom Instructions

    @discardableResult
    public func requestMicrophonePermissionIfNotDetermined() async -> Bool {
        let granted = await permissionMonitor.requestMicrophonePermissionIfNotDetermined()
        refreshCachedPermissions()
        publishProjection()
        return granted && microphoneAuthorizationState == .authorized && (permissionStatuses[.microphone] == true)
    }

    public func createCustomInstruction(
        scope: CustomInstructionScope,
        appDisplayName: String? = nil,
        instructionText: String,
        isEnabled: Bool = true,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        customInstructionRevision &+= 1
        await restoreCustomInstructionsIfNeeded()
        do {
            _ = try await customInstructionStore.createRule(
                scope: scope,
                appDisplayName: appDisplayName,
                instructionText: instructionText,
                isEnabled: isEnabled
            )
            customInstructionRevision &+= 1
            customInstructionValidationMessage = nil
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch let validationError as CustomInstructionValidationError {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = validationError.localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = CustomInstructionValidationError
                .storageFailure(error.localizedDescription)
                .localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        }
    }

    public func updateCustomInstruction(
        _ rule: CustomInstructionRule,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        customInstructionRevision &+= 1
        await restoreCustomInstructionsIfNeeded()
        do {
            _ = try await customInstructionStore.updateRule(rule)
            customInstructionRevision &+= 1
            customInstructionValidationMessage = nil
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch let validationError as CustomInstructionValidationError {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = validationError.localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = CustomInstructionValidationError
                .storageFailure(error.localizedDescription)
                .localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        }
    }

    public func deleteCustomInstruction(
        id: UUID,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        customInstructionRevision &+= 1
        await restoreCustomInstructionsIfNeeded()
        do {
            try await customInstructionStore.deleteRule(id: id)
            customInstructionRevision &+= 1
            customInstructionValidationMessage = nil
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch let validationError as CustomInstructionValidationError {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = validationError.localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = CustomInstructionValidationError
                .storageFailure(error.localizedDescription)
                .localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        }
    }

    public func reorderCustomInstructions(
        orderedIDs: [UUID],
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        customInstructionRevision &+= 1
        await restoreCustomInstructionsIfNeeded()
        do {
            _ = try await customInstructionStore.reorderRules(orderedIDs: orderedIDs)
            customInstructionRevision &+= 1
            customInstructionValidationMessage = nil
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch let validationError as CustomInstructionValidationError {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = validationError.localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = CustomInstructionValidationError
                .storageFailure(error.localizedDescription)
                .localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        }
    }

    public func setCustomInstructionEnabled(
        id: UUID,
        isEnabled: Bool,
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) async {
        guard (await resolveAndValidateStopBarrier(expectedStopBarrier)) != nil else {
            return
        }
        customInstructionRevision &+= 1
        await restoreCustomInstructionsIfNeeded()
        do {
            _ = try await customInstructionStore.setRuleEnabled(id: id, isEnabled: isEnabled)
            customInstructionRevision &+= 1
            customInstructionValidationMessage = nil
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch let validationError as CustomInstructionValidationError {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = validationError.localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        } catch {
            customInstructionRevision &+= 1
            customInstructionValidationMessage = CustomInstructionValidationError
                .storageFailure(error.localizedDescription)
                .localizedDescription
            isCustomInstructionValidationMessageFromLoadError = false
            await reloadCustomInstructionsStateFromStore(
                preserveExplicitValidationMessage: true,
                scrubInspector: true
            )
        }
    }

    public func dismissCustomInstructionValidationMessage(
        expectedStopBarrier: StopBarrierSnapshot? = nil
    ) {
        if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
            return
        }
        customInstructionValidationMessage = nil
        isCustomInstructionValidationMessageFromLoadError = false
        publishProjection()
    }

    public func activateVoiceListeningForEvaluation() async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(nil) else {
            return
        }
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier), !hasPendingOrInFlightHardStop(upTo: myStopBarrier) else {
            return
        }
        if let speechInput {
            await speechInput.setCaptureMode(.pcmEvaluationOnly)
            guard isStopBarrierCurrent(myStopBarrier), !hasPendingOrInFlightHardStop(upTo: myStopBarrier) else {
                return
            }
        }
        isMicMuted = false
        await activateVoiceModality(isUserInitiated: false, expectedStopBarrier: myStopBarrier)
    }

    public func activateTextModeForEvaluation() async {
        guard let myStopBarrier = await resolveAndValidateStopBarrier(nil) else {
            return
        }
        await restorePersistedConfigurationIfNeeded()
        guard isStopBarrierCurrent(myStopBarrier), !hasPendingOrInFlightHardStop(upTo: myStopBarrier) else { return }
        await performSwitchToTextModality(expectedStopBarrier: myStopBarrier)
        guard isStopBarrierCurrent(myStopBarrier), !hasPendingOrInFlightHardStop(upTo: myStopBarrier) else { return }
        if state != .idle {
            pendingResumeUtterance = nil
            requiresFreshObservationOnResume = false
            state = .idle
            await syncCaptureSamplingMode()
            guard isStopBarrierCurrent(myStopBarrier), !hasPendingOrInFlightHardStop(upTo: myStopBarrier) else { return }
            publishProjection()
        }
    }

    internal func ignoredInternalAbortEpochCountForTesting() -> Int {
        ignoredInternalAbortEpochs.count
    }

    internal func currentBackendIDForTesting() -> BackendID {
        backend.id
    }

    internal func currentBackendForTesting() -> any ModelBackend {
        backend
    }

    internal func adoptedEndpointKeyRevisionForTesting(for endpointID: UUID) -> UInt64 {
        adoptedEndpointKeyRevisions[endpointID, default: 0]
    }

    internal func hasPendingEndpointsConvergenceForTesting() -> Bool {
        hasPendingEndpointsConvergence
    }

    internal func adoptedControllerStateVersionForTesting() -> UInt64 {
        adoptedControllerStateVersion
    }

    internal func applyPersistedEndpointsSnapshotForTesting(_ snapshot: PersistedEndpointsSnapshot) async {
        await applyPersistedEndpointsSnapshotIfNeeded(snapshot)
    }

    internal func currentModelConfigRevisionForTesting() -> UInt64 {
        modelConfigRevision
    }

    internal func currentActiveSpeechInputSessionIDForTesting() -> UInt64? {
        activeSpeechInputSessionID
    }

    internal func isActiveSpeechInputSessionReadyForTesting() -> Bool {
        activeSpeechInputSessionReady
    }

    internal func currentActiveSpeechUtteranceIDForTesting() -> UUID? {
        activeSpeechUtteranceID
    }

    internal func requiresFreshObservationOnResumeForTesting() -> Bool {
        requiresFreshObservationOnResume
    }

    internal func latestUnacknowledgedRouteUnderlyingReadinessForTesting() -> BackendReadiness? {
        latestUnacknowledgedRouteUnderlyingReadiness
    }

    internal func drainPendingAbortEventsForTesting(targetEpoch: UInt64) async {
        await drainPendingAbortEventsIfNeeded(targetEpoch: targetEpoch)
    }

    public func setSpeechAssetManagerOverrideForTesting(_ override: (any SpeechAssetManaging)?) async {
        speechAssetsOverride = override
        let activeSpeechAssets = effectiveSpeechAssets
        supportedSpeechLocales = await activeSpeechAssets.supportedLocales()
        installedSpeechLocales = await activeSpeechAssets.installedLocales()
        publishProjection()
    }

    public func waitForActiveVoiceTurnForTesting() async {
        if let task = activeVoiceTurnTask {
            await task.value
        }
    }

    @discardableResult
    public func waitForActiveTTSTaskForTesting(timeout: Duration = .seconds(2)) async -> Bool {
        var entries: [(id: UUID?, tracked: TrackedTTSTask)] = inFlightTTSTasks.map { (id: $0.key, tracked: $0.value) }
        if entries.isEmpty, let task = activeTTSTask, let latch = activeTTSCompletionLatch {
            entries.append((id: activeTTSPlaybackID, tracked: TrackedTTSTask(task: task, completionLatch: latch)))
        }
        guard !entries.isEmpty else {
            return true
        }
        let allTasks = entries.map(\.tracked.task)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var allCompleted = true
        for entry in entries {
            let now = ContinuousClock.now
            let remaining = (now < deadline) ? now.duration(to: deadline) : .zero
            let finished = await entry.tracked.completionLatch.wait(timeout: remaining) {
                for task in allTasks {
                    task.cancel()
                }
            }
            if !finished {
                allCompleted = false
                break
            }
        }
        if !allCompleted {
            var clearedActivePlayback = false
            for entry in entries {
                if let id = entry.id {
                    inFlightTTSTasks.removeValue(forKey: id)
                    if activeTTSPlaybackID == id {
                        activeTTSPlaybackID = nil
                        activeTTSTask = nil
                        activeTTSCompletionLatch = nil
                        clearedActivePlayback = true
                    }
                } else {
                    activeTTSTask = nil
                    activeTTSCompletionLatch = nil
                    clearedActivePlayback = true
                }
            }
            if clearedActivePlayback || (inFlightTTSTasks.isEmpty && activeTTSTask == nil) {
                isTTSSpeaking = false
                currentlySpokenReplyText = nil
                publishProjection()
            }
        }
        return allCompleted
    }

    public func currentHandledSpeechEventCount() -> UInt64 {
        handledSpeechEventCount
    }

    public func currentDesiredModalityAfterPermissionGrantForTesting() -> InputModality? {
        desiredModalityAfterPermissionGrant
    }

    /// Resolves `rawIdentifierOrName` against running regular applications:
    /// 1. Exact case-insensitive `bundleIdentifier` match on a running regular app -> returns canonical `bundleIdentifier`.
    /// 2. Unique case-insensitive `localizedName` or `bundleDisplayName` match (`1` distinct `bundleIdentifier`) -> returns canonical `bundleIdentifier`.
    /// 3. `0` matches or `>= 2` distinct `bundleIdentifier`s sharing that display name -> returns `nil` (fail closed).
    public static func resolveRunningApplicationBundleIdentifier(
        rawIdentifierOrName: String,
        runningApplications: [RunningApplicationDescriptor]
    ) -> String? {
        let trimmed = rawIdentifierOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !runningApplications.isEmpty else {
            return nil
        }

        let normalizedQuery = normalizeAppLookupToken(trimmed)
        let strippedDotAppQuery = normalizedQuery.hasSuffix(".app")
            ? String(normalizedQuery.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            : normalizedQuery
        guard !strippedDotAppQuery.isEmpty else {
            return nil
        }

        // 1. Exact case-insensitive CFBundleIdentifier match among running regular applications.
        var exactBundleByLower: [String: String] = [:]
        for app in runningApplications {
            let bundle = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundle.isEmpty else {
                continue
            }
            if bundle.lowercased() == normalizedQuery {
                exactBundleByLower[bundle.lowercased()] = bundle
            }
        }
        if exactBundleByLower.count == 1, let canonicalBundle = exactBundleByLower.values.first {
            return canonicalBundle
        }

        // 2. Unique case-insensitive localizedName or bundleDisplayName match (refuses 0 or >= 2 distinct bundleIDs).
        var displayNameMatchedByLower: [String: String] = [:]
        for app in runningApplications {
            let bundle = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundle.isEmpty else {
                continue
            }
            let candidates = [
                app.localizedName ?? "",
                app.bundleDisplayName ?? ""
            ]
            for name in candidates {
                var normName = normalizeAppLookupToken(name)
                if normName.hasSuffix(".app") {
                    normName = String(normName.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if !normName.isEmpty && normName == strippedDotAppQuery {
                    displayNameMatchedByLower[bundle.lowercased()] = bundle
                    break
                }
            }
        }

        guard displayNameMatchedByLower.count == 1,
              let uniqueBundleID = displayNameMatchedByLower.values.first else {
            return nil
        }
        return uniqueBundleID
    }

    private static func normalizeAppLookupToken(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func matchesActiveListeningSession(_ eventSessionID: UInt64?) -> Bool {
        guard let eventSessionID else {
            return true
        }
        guard let activeID = activeSpeechInputSessionID, activeID > 0 else {
            return false
        }
        return eventSessionID == activeID
    }

    fileprivate func handleSpeechInputEvent(_ event: SpeechInputEvent) async {
        defer { handledSpeechEventCount &+= 1 }
        switch event {
        case .failure(let failure, let eventSessionID):
            guard voiceListeningIntentActive,
                  let activeID = activeSpeechInputSessionID,
                  activeID > 0,
                  activeID == voiceActivationGeneration else {
                return
            }
            let isActivatingSession: Bool
            let activatingStateGuard: VoiceActivationStateGuard?
            if let pendingContext = pendingVoiceActivationContext,
               pendingContext.generation == activeID,
               isStopBarrierCurrent(pendingContext.stopBarrier) {
                isActivatingSession = true
                activatingStateGuard = pendingContext.stateGuard
            } else {
                isActivatingSession = false
                activatingStateGuard = nil
            }
            if !isActivatingSession {
                guard inputModality == .voice,
                      !isMicMuted,
                      state != .stopped else {
                    return
                }
            }
            if let eventSessionID, eventSessionID != activeID {
                return
            }
            await handleSpeechInputFailure(
                failure,
                expectedActivationGeneration: activeID,
                stateGuard: activatingStateGuard
            )

        case .utteranceEnded(let utteranceID, _, let eventSessionID):
            guard matchesActiveListeningSession(eventSessionID) else {
                markUtteranceRetired(utteranceID)
                return
            }
            guard !retiredSpeechUtteranceSet.contains(utteranceID) else {
                return
            }
            if let gen = utteranceGenerationByID[utteranceID], gen < speechUtteranceGeneration {
                markUtteranceRetired(utteranceID)
                return
            }
            let expectedGeneration = utteranceGenerationByID[utteranceID] ?? speechUtteranceGeneration
            let matchesActiveUtterance = (activeSpeechUtteranceID == utteranceID)
            let matchesOnset = (speculativeOnsetUtteranceID == utteranceID)
            let matchesPreviewRing = (activeSpeculativePreviewRing?.utteranceID == utteranceID)
            let matchesUncommittedCorrection = (activeCorrectionUtteranceID == utteranceID)
            let matchesPhase1: Bool
            switch speculativeEngine.phase1State {
            case .inactive:
                matchesPhase1 = false
            case .capturingOnset(let id, _):
                matchesPhase1 = (id == utteranceID)
            case .previewing(let target, _, _):
                matchesPhase1 = (target.utteranceID == utteranceID)
            case .cancelledByNegationOrCorrection(let id, _, _):
                matchesPhase1 = (id == utteranceID)
            }
            if matchesActiveUtterance || matchesOnset || matchesPreviewRing || matchesPhase1 || matchesUncommittedCorrection {
                transcriptStore.upsertVolatileUserText("", turnID: utteranceID, modality: .voice)
                if matchesUncommittedCorrection {
                    activeCorrectionUtteranceID = nil
                    activeCorrectionPreEpoch = nil
                    activeCorrectionTriggerTicks = nil
                    isExecutingMidTaskCorrection = false
                    activeTaskGoalSummary = nil
                }
                if matchesOnset {
                    speculativeOnsetCaptureTask?.cancel()
                    speculativeOnsetCaptureTask = nil
                    speculativeOnsetSnapshot = nil
                    speculativeOnsetSnapshotFrontmostPID = nil
                    speculativeOnsetUtteranceID = nil
                    speculativeOnsetRefreshAttemptedForUtteranceID = nil
                    speculativeOnsetRefreshAttemptedPID = nil
                }
                if matchesPhase1 {
                    speculativeEngine.reset()
                }
                if matchesActiveUtterance {
                    activeSpeechUtteranceID = nil
                }
                if matchesPreviewRing {
                    previewPresentationGeneration &+= 1
                    let myPreviewGen = previewPresentationGeneration
                    let myBridgeSeq = overlayBridgeSequence
                    let targetBridge = self.overlayBridge
                    if let targetBridge {
                        _ = await targetBridge.setSpeculativePreview(nil, appearanceMode: appearanceMode)
                        if let hook = onAfterSpeculativePreviewSetForTesting {
                            onAfterSpeculativePreviewSetForTesting = nil
                            await hook(nil)
                        }
                    }
                    if previewPresentationGeneration == myPreviewGen && overlayBridgeSequence == myBridgeSeq {
                        activeSpeculativePreviewRing = nil
                    }
                    if utteranceGenerationByID[utteranceID] != nil,
                       !isCurrentSpeechUtteranceGeneration(utteranceID, expectedGeneration: expectedGeneration) {
                        return
                    }
                }
                if matchesUncommittedCorrection
                    || (!hasActiveLiveVoiceUtterance && (pendingVoiceLocaleSwitchOnListening != nil || activeSpeechInputSessionRequiresLocaleReconcile)) {
                    if isAcceptingLiveSpeechEvents() {
                        await applyPendingVoiceLocaleSwitchIfIdleListening()
                    }
                }
                publishProjection()
            }

        case .speechStarted(let utteranceID, _, let atContinuousTicks, let eventSessionID):
            guard matchesActiveListeningSession(eventSessionID) else {
                markUtteranceRetired(utteranceID)
                return
            }
            guard !retiredSpeechUtteranceSet.contains(utteranceID) else {
                return
            }
            if let seenEpoch = seenSpeechUtteranceEpochByID[utteranceID],
               seenEpoch != speechListeningSessionEpoch {
                markUtteranceRetired(utteranceID)
                return
            }
            if let existingGen = utteranceGenerationByID[utteranceID], existingGen < speechUtteranceGeneration {
                markUtteranceRetired(utteranceID)
                return
            }
            guard isAcceptingLiveSpeechEvents(),
                  let voiceStopBarrier = activeVoiceSessionStopBarrier else {
                markUtteranceRetired(utteranceID)
                return
            }
            recordSeenSpeechUtterance(utteranceID, sessionEpoch: speechListeningSessionEpoch)
            let expectedGeneration = registerOrAdvanceSpeechUtteranceGeneration(for: utteranceID)
            activeSpeechUtteranceID = utteranceID

            if state == .thinking || state == .acting {
                await triggerMidTaskSpokenBargeIn(
                    utteranceID: utteranceID,
                    triggerTicks: atContinuousTicks,
                    expectedGeneration: expectedGeneration
                )
            } else if isTTSSpeaking {
                await stopAllTTSImmediately()
            }

            guard isCurrentSpeechUtteranceGeneration(utteranceID, expectedGeneration: expectedGeneration),
                  isAcceptingLiveSpeechEvents(),
                  isStopBarrierCurrent(voiceStopBarrier) else {
                return
            }

            let directive = speculativeEngine.handleSpeechStarted(
                utteranceID: utteranceID,
                atContinuousTicks: atContinuousTicks
            )
            if case .triggerOnsetSnapshotCapture(let onsetID, _) = directive {
                startSpeculativeOnsetSnapshotCapture(for: onsetID)
            }
            publishProjection()

        case .transcript(let segment):
            guard matchesActiveListeningSession(segment.listeningSessionID) else {
                markUtteranceRetired(segment.utteranceID)
                return
            }
            guard !retiredSpeechUtteranceSet.contains(segment.utteranceID) else {
                return
            }
            if let seenEpoch = seenSpeechUtteranceEpochByID[segment.utteranceID],
               seenEpoch != speechListeningSessionEpoch {
                markUtteranceRetired(segment.utteranceID)
                return
            }
            if let existingGen = utteranceGenerationByID[segment.utteranceID], existingGen < speechUtteranceGeneration {
                markUtteranceRetired(segment.utteranceID)
                return
            }
            guard isAcceptingLiveSpeechEvents(),
                  let voiceStopBarrier = activeVoiceSessionStopBarrier else {
                markUtteranceRetired(segment.utteranceID)
                return
            }
            recordSeenSpeechUtterance(segment.utteranceID, sessionEpoch: speechListeningSessionEpoch)
            let expectedGeneration = registerOrAdvanceSpeechUtteranceGeneration(for: segment.utteranceID)

            if state == .thinking || state == .acting {
                await triggerMidTaskSpokenBargeIn(
                    utteranceID: segment.utteranceID,
                    triggerTicks: segment.speechStartContinuousTicks,
                    expectedGeneration: expectedGeneration
                )
            } else if isTTSSpeaking {
                await stopAllTTSImmediately()
            }

            guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                  isAcceptingLiveSpeechEvents(),
                  isStopBarrierCurrent(voiceStopBarrier) else {
                return
            }

            if !segment.isFinal {
                if activeSpeechUtteranceID != segment.utteranceID {
                    speculativeOnsetRefreshAttemptedForUtteranceID = nil
                    speculativeOnsetRefreshAttemptedPID = nil
                }
                activeSpeechUtteranceID = segment.utteranceID
                transcriptStore.upsertVolatileUserText(
                    segment.text,
                    turnID: segment.utteranceID,
                    modality: .voice
                )

                // Advisory #1: Cancel immediately on negation/correction without waiting on onset/refresh capture.
                let alreadyCancelledForUtterance: Bool
                if case .cancelledByNegationOrCorrection(let cancelledID, _, _) = speculativeEngine.phase1State,
                   cancelledID == segment.utteranceID {
                    alreadyCancelledForUtterance = true
                } else {
                    alreadyCancelledForUtterance = false
                }
                if alreadyCancelledForUtterance || NegationAndCorrectionLexicon.firstMatch(in: segment.text) != nil {
                    let directive = speculativeEngine.handleTranscriptSegment(
                        segment,
                        snapshot: nil,
                        runningApplications: [],
                        isListeningAndActionPermitted: false
                    )
                    if case .cancelPreviewAndPreActions = directive {
                        speculativeOnsetCaptureTask?.cancel()
                        speculativeOnsetCaptureTask = nil
                        await clearSpeculativePreviewRingOnly()
                        guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                              isStopBarrierCurrent(voiceStopBarrier) else {
                            return
                        }
                    }
                    publishProjection()
                    return
                }

                var snapshotForPhase1: ObservationSnapshot? =
                    (speculativeOnsetUtteranceID == segment.utteranceID) ? speculativeOnsetSnapshot : nil
                if snapshotForPhase1 == nil {
                    if speculativeOnsetUtteranceID == segment.utteranceID,
                       let onsetTask = speculativeOnsetCaptureTask {
                        snapshotForPhase1 = await onsetTask.value
                        guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                              isStopBarrierCurrent(voiceStopBarrier) else {
                            return
                        }
                        if speculativeOnsetUtteranceID == segment.utteranceID,
                           let snap = snapshotForPhase1 {
                            speculativeOnsetSnapshot = snap
                            speculativeOnsetSnapshotFrontmostPID = snap.frontmostPID
                            latestObservationSnapshot = snap
                        }
                    } else if !permissionMonitor.preflightCapture(requiresScreenRecording: false).isGranted {
                        snapshotForPhase1 = latestObservationSnapshot
                    }
                }

                if permissionMonitor.preflightCapture(requiresScreenRecording: false).isGranted {
                    let liveFrontPID = (runningAppResolver as? any FrontmostApplicationPIDResolving)?.frontmostApplicationPID()
                    let alreadyRefreshedForCurrent =
                        (speculativeOnsetRefreshAttemptedForUtteranceID == segment.utteranceID
                         && speculativeOnsetRefreshAttemptedPID == liveFrontPID)
                    let needsPIDRefresh =
                        (liveFrontPID != nil
                         && snapshotForPhase1 != nil
                         && snapshotForPhase1!.frontmostPID != liveFrontPID
                         && speculativeOnsetSnapshotFrontmostPID != liveFrontPID)
                    let needsContentRefresh =
                        (snapshotForPhase1 == nil)
                        || snapshotForPhase1!.candidates.isEmpty
                        || snapshotForPhase1!.isPartialSnapshot
                    if (needsPIDRefresh || needsContentRefresh) && !alreadyRefreshedForCurrent {
                        speculativeOnsetRefreshAttemptedForUtteranceID = segment.utteranceID
                        speculativeOnsetRefreshAttemptedPID = liveFrontPID
                        snapshotEpochCounter &+= 1
                        let snap = await perception.captureSnapshot(epoch: snapshotEpochCounter)
                        guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                              isStopBarrierCurrent(voiceStopBarrier) else {
                            return
                        }
                        speculativeOnsetUtteranceID = segment.utteranceID
                        speculativeOnsetSnapshot = snap
                        speculativeOnsetSnapshotFrontmostPID = liveFrontPID ?? snap.frontmostPID
                        latestObservationSnapshot = snap
                        snapshotForPhase1 = snap
                    }
                }

                guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                      isStopBarrierCurrent(voiceStopBarrier) else {
                    return
                }
                guard isAcceptingLiveSpeechEvents() else {
                    await clearSpeculativePreviewIfNeeded()
                    return
                }

                let canExecutePreAction = (state == .listening) && permissionMonitor.preflightAction().isGranted
                let directive = speculativeEngine.handleTranscriptSegment(
                    segment,
                    snapshot: snapshotForPhase1,
                    runningApplications: runningAppResolver.runningRegularApplications(),
                    isListeningAndActionPermitted: canExecutePreAction
                )

                switch directive {
                case .noChange, .triggerOnsetSnapshotCapture, .commitFinalUtteranceToPhase2:
                    publishProjection()

                case .cancelPreviewAndPreActions:
                    await clearSpeculativePreviewRingOnly()
                    guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                          isStopBarrierCurrent(voiceStopBarrier) else {
                        return
                    }
                    publishProjection()

                case .presentOrUpdatePreviewTarget(let target, let optionalPreAction):
                    let myBridgeSeq = overlayBridgeSequence
                    previewPresentationGeneration &+= 1
                    let myPreviewGen = previewPresentationGeneration
                    let targetBridge = self.overlayBridge
                    let presenterAvailable: Bool
                    let renderedRing: SpeculativePreviewRing?
                    if let targetBridge {
                        presenterAvailable = await targetBridge.checkHasPresenter()
                        guard overlayBridgeSequence == myBridgeSeq,
                              previewPresentationGeneration == myPreviewGen,
                              isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                              isAcceptingLiveSpeechEvents(),
                              isStopBarrierCurrent(voiceStopBarrier) else {
                            return
                        }
                        if presenterAvailable {
                            renderedRing = await targetBridge.setSpeculativePreview(
                                target,
                                appearanceMode: appearanceMode
                            )
                            if let hook = onAfterSpeculativePreviewSetForTesting {
                                onAfterSpeculativePreviewSetForTesting = nil
                                await hook(target)
                            }
                        } else {
                            renderedRing = Self.makeHeadlessFallbackPreviewRing(from: target)
                        }
                    } else {
                        presenterAvailable = false
                        renderedRing = Self.makeHeadlessFallbackPreviewRing(from: target)
                    }
                    guard overlayBridgeSequence == myBridgeSeq,
                          previewPresentationGeneration == myPreviewGen,
                          isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                          isAcceptingLiveSpeechEvents(),
                          isStopBarrierCurrent(voiceStopBarrier) else {
                        if let targetBridge, presenterAvailable {
                            if overlayBridgeSequence != myBridgeSeq {
                                _ = await targetBridge.setSpeculativePreview(nil, appearanceMode: appearanceMode)
                            } else if previewPresentationGeneration == myPreviewGen {
                                previewPresentationGeneration &+= 1
                                let cleanupGen = previewPresentationGeneration
                                _ = await targetBridge.setSpeculativePreview(nil, appearanceMode: appearanceMode)
                                if previewPresentationGeneration == cleanupGen && overlayBridgeSequence == myBridgeSeq {
                                    activeSpeculativePreviewRing = nil
                                }
                            }
                        }
                        return
                    }
                    activeSpeculativePreviewRing = renderedRing
                    speculativeEngine.recordRenderedPreviewRing(renderedRing)
                    publishProjection()
                    if let preAction = optionalPreAction {
                        guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                              isAcceptingLiveSpeechEvents(),
                              isStopBarrierCurrent(voiceStopBarrier) else {
                            return
                        }
                        await executeReversiblePreAction(
                            preAction,
                            snapshot: snapshotForPhase1,
                            expectedStopBarrier: voiceStopBarrier
                        )
                    }

                case .executeReversiblePreAction(_, let preAction):
                    publishProjection()
                    guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                          isAcceptingLiveSpeechEvents(),
                          isStopBarrierCurrent(voiceStopBarrier) else {
                        return
                    }
                    await executeReversiblePreAction(
                        preAction,
                        snapshot: snapshotForPhase1,
                        expectedStopBarrier: voiceStopBarrier
                    )
                }
                return
            }

            // Phase 2: `segment.isFinal == true`
            guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                  isAcceptingLiveSpeechEvents(),
                  isStopBarrierCurrent(voiceStopBarrier) else {
                return
            }
            _ = speculativeEngine.handleTranscriptSegment(
                segment,
                snapshot: speculativeOnsetSnapshot,
                runningApplications: [],
                isListeningAndActionPermitted: false
            )
            activeSpeechUtteranceID = nil
            speculativeOnsetCaptureTask?.cancel()
            speculativeOnsetCaptureTask = nil
            speculativeOnsetSnapshot = nil
            speculativeOnsetSnapshotFrontmostPID = nil
            speculativeOnsetUtteranceID = nil
            speculativeOnsetRefreshAttemptedForUtteranceID = nil
            speculativeOnsetRefreshAttemptedPID = nil
            await clearSpeculativePreviewRingOnly()

            guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                  isAcceptingLiveSpeechEvents(),
                  isStopBarrierCurrent(voiceStopBarrier) else {
                return
            }

            let trimmedFinal = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedFinal.isEmpty else {
                let wasUncommittedCorrection = (activeCorrectionUtteranceID == segment.utteranceID)
                if wasUncommittedCorrection {
                    activeCorrectionUtteranceID = nil
                    activeCorrectionPreEpoch = nil
                    activeCorrectionTriggerTicks = nil
                    isExecutingMidTaskCorrection = false
                    activeTaskGoalSummary = nil
                }
                transcriptStore.upsertVolatileUserText(
                    "",
                    turnID: segment.utteranceID,
                    modality: .voice
                )
                if wasUncommittedCorrection
                    || (!hasActiveLiveVoiceUtterance && (pendingVoiceLocaleSwitchOnListening != nil || activeSpeechInputSessionRequiresLocaleReconcile)) {
                    await applyPendingVoiceLocaleSwitchIfIdleListening()
                }
                publishProjection()
                return
            }

            if composerTypingState.holdsMotor {
                composerTypingState = .inactive
                resumeAllComposerHoldWaiters()
                await motorExecutor.setComposerMotorHold(false)
                guard isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                      isAcceptingLiveSpeechEvents(),
                      isStopBarrierCurrent(voiceStopBarrier) else {
                    return
                }
            }

            let isCorrectionCommit = (activeCorrectionUtteranceID == segment.utteranceID)
            activeCorrectionUtteranceID = nil
            if !isCorrectionCommit {
                stalePostCorrectionActionCount = 0
                countedStaleMotorStepIndices.removeAll()
                activeCorrectionPreEpoch = nil
                activeCorrectionTriggerTicks = nil
                isExecutingMidTaskCorrection = false
                activeTaskGoalSummary = trimmedFinal
                interruptedTurnMinStepIndex = stepCounter + 1
                planRevision &+= 1
            } else {
                isExecutingMidTaskCorrection = true
                interruptedTurnMinStepIndex = stepCounter + 1
            }
            lastSpokenReplyTextInTurn = nil
            turnGeneration &+= 1
            let generation = turnGeneration
            let turnID = segment.utteranceID

            transcriptStore.recordFinalUserText(
                trimmedFinal,
                turnID: turnID,
                modality: .voice
            )

            if VisualTurnPolicy.isClearAnnotationsCommand(trimmedFinal, hasActiveOverlays: hasActiveOverlays) {
                let clearStopBarrier = voiceStopBarrier
                guard isStopBarrierCurrent(clearStopBarrier),
                      !hasPendingOrInFlightHardStop(upTo: clearStopBarrier) else {
                    return
                }
                pendingResumeUtterance = nil
                requiresFreshObservationOnResume = false
                isExecutingMidTaskCorrection = false
                let myBridgeSeq = overlayBridgeSequence
                overlayPresentationGeneration &+= 1
                let myOverlayGen = overlayPresentationGeneration
                previewPresentationGeneration &+= 1
                let myPreviewGen = previewPresentationGeneration
                lastCommittedAnnotationPayload = nil
                if let overlayBridge {
                    await overlayBridge.clearAll()
                }
                if overlayBridgeSequence == myBridgeSeq && overlayPresentationGeneration == myOverlayGen {
                    activeAnnotations.removeAll()
                    hasActiveOverlays = false
                }
                if overlayBridgeSequence == myBridgeSeq && previewPresentationGeneration == myPreviewGen {
                    activeSpeculativePreviewRing = nil
                    speculativeEngine.recordRenderedPreviewRing(nil)
                }
                guard isStopBarrierCurrent(clearStopBarrier),
                      isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration),
                      isAcceptingLiveSpeechEvents() else {
                    publishProjection()
                    return
                }
                let reply = Self.prefersJapaneseText(for: trimmedFinal, localeIdentifier: selectedSpeechLocale)
                    ? "注釈を消去しました。"
                    : "Cleared annotations."
                transcriptStore.recordFinalAssistantReply(
                    reply,
                    turnID: turnID,
                    modality: .voice
                )
                await enterRestingStateForCurrentModality(expectedStopBarrier: clearStopBarrier)
                guard isStopBarrierCurrent(clearStopBarrier),
                      isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration) else {
                    await syncCaptureSamplingMode()
                    return
                }
                await syncCaptureSamplingMode()
                guard isStopBarrierCurrent(clearStopBarrier),
                      isCurrentSpeechUtteranceGeneration(segment.utteranceID, expectedGeneration: expectedGeneration) else {
                    return
                }
                publishProjection()
                return
            }

            guard isStopBarrierCurrent(voiceStopBarrier),
                  !hasPendingOrInFlightHardStop(upTo: voiceStopBarrier) else {
                return
            }
            pendingResumeUtterance = trimmedFinal
            publishProjection()

            // Run Phase 2 asynchronously so the `speechInput.events` consumer loop remains responsive to mid-task barge-in!
            let stopBarrier = voiceStopBarrier
            let weakSelf = WeakSendableBox(self)
            activeVoiceTurnTask = Task {
                guard let coordinator = weakSelf.value else {
                    return
                }
                await coordinator.executeTurnPipeline(
                    userUtterance: trimmedFinal,
                    turnID: turnID,
                    generation: generation,
                    expectedStopBarrier: stopBarrier
                )
            }
        }
    }

    private func triggerMidTaskSpokenBargeIn(
        utteranceID: UUID,
        triggerTicks: UInt64,
        expectedGeneration: UInt64
    ) async {
        guard isAcceptingLiveSpeechEvents() else {
            return
        }
        let preCorrectionEpoch = abortController.currentEpoch()
        planRevision &+= 1
        turnGeneration &+= 1
        silentBumpAbortEpoch()
        abortController.setActingState(false)
        discardAllUnfinalizedAssistantPreviews()
        spawnBackendCancellation(for: backend)
        if activeSpeechUtteranceID != utteranceID {
            speculativeOnsetRefreshAttemptedForUtteranceID = nil
            speculativeOnsetRefreshAttemptedPID = nil
            activeSpeechUtteranceID = utteranceID
        }
        state = .listening

        if composerTypingState.holdsMotor {
            composerTypingState = .inactive
            resumeAllComposerHoldWaiters()
            await motorExecutor.setComposerMotorHold(false)
            guard isCurrentSpeechUtteranceGeneration(utteranceID, expectedGeneration: expectedGeneration),
                  isAcceptingLiveSpeechEvents() else {
                return
            }
        } else {
            resumeAllComposerHoldWaiters()
        }

        await stopAllTTSImmediately()
        guard isCurrentSpeechUtteranceGeneration(utteranceID, expectedGeneration: expectedGeneration),
              isAcceptingLiveSpeechEvents() else {
            return
        }

        let drainedRecords = await motorExecutor.drainDispatchLog()
        guard isCurrentSpeechUtteranceGeneration(utteranceID, expectedGeneration: expectedGeneration),
              isAcceptingLiveSpeechEvents() else {
            return
        }

        activeCorrectionUtteranceID = utteranceID
        activeCorrectionPreEpoch = preCorrectionEpoch
        activeCorrectionTriggerTicks = triggerTicks
        if activeTaskGoalSummary == nil {
            activeTaskGoalSummary = pendingResumeUtterance
        }
        isExecutingMidTaskCorrection = true

        for record in drainedRecords
        where record.kind != .cgCursorEaseMove
            && record.stepIndex >= interruptedTurnMinStepIndex
            && record.emittedAtContinuousTicks > triggerTicks {
            if countedStaleMotorStepIndices.insert(record.stepIndex).inserted {
                stalePostCorrectionActionCount += 1
            }
        }

        await syncCaptureSamplingMode()
        guard isCurrentSpeechUtteranceGeneration(utteranceID, expectedGeneration: expectedGeneration),
              isAcceptingLiveSpeechEvents() else {
            return
        }
        publishProjection()
    }

    private func recordStalePostCorrectionMotorExecutionIfApplicable(
        outcome: MotorOutcome,
        tokenEpoch: UInt64
    ) {
        guard case .executed(let record) = outcome,
              record.kind != .cgCursorEaseMove,
              activeCorrectionPreEpoch == tokenEpoch,
              let corrTicks = activeCorrectionTriggerTicks,
              record.emittedAtContinuousTicks > corrTicks else {
            return
        }
        if countedStaleMotorStepIndices.insert(record.stepIndex).inserted {
            stalePostCorrectionActionCount += 1
        }
    }

    private func startSpeculativeOnsetSnapshotCapture(for utteranceID: UUID) {
        speculativeOnsetCaptureTask?.cancel()
        speculativeOnsetSnapshot = nil
        speculativeOnsetSnapshotFrontmostPID = nil
        speculativeOnsetUtteranceID = utteranceID
        speculativeOnsetRefreshAttemptedForUtteranceID = nil
        speculativeOnsetRefreshAttemptedPID = nil

        guard permissionMonitor.preflightCapture(requiresScreenRecording: false).isGranted else {
            speculativeOnsetSnapshot = latestObservationSnapshot
            speculativeOnsetSnapshotFrontmostPID = latestObservationSnapshot?.frontmostPID
            speculativeOnsetCaptureTask = nil
            return
        }

        snapshotEpochCounter &+= 1
        let epoch = snapshotEpochCounter
        let capturedPerception = perception
        let weakSelf = WeakSendableBox(self)

        speculativeOnsetCaptureTask = Task {
            let snap = await capturedPerception.captureSnapshot(epoch: epoch)
            guard !Task.isCancelled else {
                return nil
            }
            if let coordinator = weakSelf.value {
                await coordinator.recordSpeculativeOnsetSnapshot(snap, for: utteranceID)
            }
            return snap
        }
    }

    private func recordSpeculativeOnsetSnapshot(
        _ snapshot: ObservationSnapshot,
        for utteranceID: UUID
    ) {
        guard speculativeOnsetUtteranceID == utteranceID else {
            return
        }
        if let existing = speculativeOnsetSnapshot, existing.epoch > snapshot.epoch {
            return
        }
        speculativeOnsetSnapshot = snapshot
        speculativeOnsetSnapshotFrontmostPID = snapshot.frontmostPID
        latestObservationSnapshot = snapshot
    }

    private func executeReversiblePreAction(
        _ preAction: ReversiblePreActionKind,
        snapshot: ObservationSnapshot?,
        expectedStopBarrier: StopBarrierSnapshot
    ) async {
        guard state == .listening,
              inputModality == .voice,
              !isMicMuted,
              isStopBarrierCurrent(expectedStopBarrier),
              !hasPendingOrInFlightHardStop(upTo: expectedStopBarrier),
              permissionMonitor.preflightAction().isGranted else {
            return
        }

        switch preAction {
        case .activateApplication(let rawBundleOrName, _):
            guard let canonicalBundleID = Self.resolveRunningApplicationBundleIdentifier(
                rawIdentifierOrName: rawBundleOrName,
                runningApplications: runningAppResolver.runningRegularApplications()
            ) else {
                return
            }
            guard isStopBarrierCurrent(expectedStopBarrier),
                  !hasPendingOrInFlightHardStop(upTo: expectedStopBarrier) else {
                return
            }
            let action = ActionSpec(
                target: nil,
                kind: .activateApp,
                parameters: ActionParameters(bundleIdentifier: canonicalBundleID)
            )
            let token = abortController.issueToken(isSessionActing: false)
            guard isStopBarrierCurrent(expectedStopBarrier),
                  !hasPendingOrInFlightHardStop(upTo: expectedStopBarrier),
                  !token.isAborted else {
                return
            }
            stepCounter += 1
            _ = await motorExecutor.executeResolved(
                action: action,
                candidate: nil,
                targetContext: .empty,
                snapshotEpoch: snapshot?.epoch ?? snapshotEpochCounter,
                stepIndex: stepCounter,
                speedProfile: actionSpeedProfile,
                abortToken: token
            )

        case .scrollViewport(let deltaXPt, let deltaYPt):
            guard isStopBarrierCurrent(expectedStopBarrier),
                  !hasPendingOrInFlightHardStop(upTo: expectedStopBarrier) else {
                return
            }
            let action = ActionSpec(
                target: nil,
                kind: .scroll,
                parameters: ActionParameters(
                    scrollDeltaXPt: deltaXPt,
                    scrollDeltaYPt: deltaYPt
                )
            )
            let token = abortController.issueToken(isSessionActing: false)
            guard isStopBarrierCurrent(expectedStopBarrier),
                  !hasPendingOrInFlightHardStop(upTo: expectedStopBarrier),
                  !token.isAborted else {
                return
            }
            stepCounter += 1
            _ = await motorExecutor.executeResolved(
                action: action,
                candidate: nil,
                targetContext: .empty,
                snapshotEpoch: snapshot?.epoch ?? snapshotEpochCounter,
                stepIndex: stepCounter,
                speedProfile: actionSpeedProfile,
                abortToken: token
            )

        case .focusContainerCandidate:
            // Strictly zero clicks, value edits, or shortcuts in Phase 1 (DESIGN.md §4.6, Condition (v)).
            break
        }
    }

    private func clearSpeculativePreviewIfNeeded() async {
        speculativeEngine.reset()
        speculativeOnsetCaptureTask?.cancel()
        speculativeOnsetCaptureTask = nil
        speculativeOnsetSnapshot = nil
        speculativeOnsetSnapshotFrontmostPID = nil
        speculativeOnsetUtteranceID = nil
        speculativeOnsetRefreshAttemptedForUtteranceID = nil
        speculativeOnsetRefreshAttemptedPID = nil
        await clearSpeculativePreviewRingOnly()
    }

    private func clearSpeculativePreviewRingOnly() async {
        previewPresentationGeneration &+= 1
        let myPreviewGen = previewPresentationGeneration
        let myBridgeSeq = overlayBridgeSequence
        let targetBridge = self.overlayBridge
        if let targetBridge {
            _ = await targetBridge.setSpeculativePreview(nil, appearanceMode: appearanceMode)
            if let hook = onAfterSpeculativePreviewSetForTesting {
                onAfterSpeculativePreviewSetForTesting = nil
                await hook(nil)
            }
        }
        if previewPresentationGeneration == myPreviewGen && overlayBridgeSequence == myBridgeSeq {
            activeSpeculativePreviewRing = nil
        }
    }

    private static func makeHeadlessFallbackPreviewRing(
        from target: SpeculativePreviewTarget
    ) -> SpeculativePreviewRing {
        let badgeRect = CGRect(
            x: target.highlightRectQuartzPt.minX,
            y: max(0.0, target.highlightRectQuartzPt.minY - 20.0),
            width: 58.0,
            height: 18.0
        )
        return SpeculativePreviewRing(
            utteranceID: target.utteranceID,
            snapshotEpoch: target.snapshotEpoch,
            candidateID: target.candidateID,
            displayID: CGMainDisplayID(),
            anchorRectQuartzPt: target.anchorRectQuartzPt,
            highlightRectQuartzPt: target.highlightRectQuartzPt,
            badgeRectQuartzPt: badgeRect,
            matchedTerm: target.matchedTerm,
            renderedAtContinuousTicks: MonotonicTime.nowTicks()
        )
    }

    private func launchVoiceModeTTSIfEligible(
        replyText: String,
        abortToken: AbortToken
    ) {
        guard let speechOutput,
              inputModality == .voice,
              !isMicMuted,
              !isTTSMuted,
              !abortToken.isAborted else {
            return
        }
        let conciseReply = TranscriptStore.conciseReplyText(from: replyText, maxSentences: 2)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !conciseReply.isEmpty else {
            return
        }
        if lastSpokenReplyTextInTurn == conciseReply {
            return
        }

        activeTTSTask?.cancel()
        ttsPlaybackGeneration &+= 1
        let playbackID = UUID()
        activeTTSPlaybackID = playbackID
        currentlySpokenReplyText = conciseReply
        lastSpokenReplyTextInTurn = conciseReply
        isTTSSpeaking = true

        let request = TTSUtteranceRequest(
            utteranceID: playbackID,
            rawReplyText: conciseReply,
            localeIdentifier: selectedSpeechLocale,
            voiceIdentifier: ttsVoiceIdentifier,
            normalizedRate: ttsRate
        )
        let configuredVoice = ttsVoiceIdentifier
        let configuredRate = ttsRate
        let configuredMuted = isTTSMuted
        let weakSelf = WeakSendableBox(self)

        let completionLatch = CoordinatorTaskCompletionLatch()
        let task = Task {
            defer { completionLatch.markCompleted() }
            await speechOutput.configurePreferences(
                voiceIdentifier: configuredVoice,
                normalizedRate: configuredRate,
                isMuted: configuredMuted
            )
            if !Task.isCancelled && !abortToken.isAborted,
               let coordinator = weakSelf.value,
               await coordinator.isTTSPlaybackStillActive(playbackID),
               !Task.isCancelled && !abortToken.isAborted {
                let outcome = await speechOutput.speak(request, abortToken: abortToken)
                await coordinator.handleTTSPlaybackFinished(
                    playbackID: playbackID,
                    outcome: outcome
                )
            }
            if let coordinator = weakSelf.value {
                await coordinator.removeInFlightTTSTask(id: playbackID)
            }
        }
        activeTTSTask = task
        activeTTSCompletionLatch = completionLatch
        inFlightTTSTasks[playbackID] = TrackedTTSTask(task: task, completionLatch: completionLatch)
    }

    private func removeInFlightTTSTask(id: UUID) {
        inFlightTTSTasks.removeValue(forKey: id)
    }

    private func isTTSPlaybackStillActive(_ playbackID: UUID) -> Bool {
        activeTTSPlaybackID == playbackID
            && inputModality == .voice
            && !isMicMuted
            && !isTTSMuted
    }

    private func handleTTSPlaybackFinished(
        playbackID: UUID,
        outcome: TTSPlaybackOutcome
    ) {
        guard activeTTSPlaybackID == playbackID else {
            return
        }
        activeTTSPlaybackID = nil
        activeTTSTask = nil
        activeTTSCompletionLatch = nil
        currentlySpokenReplyText = nil
        isTTSSpeaking = false
        if case .failed(let detail) = outcome {
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            lastAudioDiagnosticNotice = trimmed.isEmpty
                ? "Local speech synthesis unavailable."
                : trimmed
        }
        publishProjection()
    }

    private func cancelLocalTTSStateSynchronously() {
        activeTTSTask?.cancel()
        activeTTSTask = nil
        activeTTSCompletionLatch = nil
        activeTTSPlaybackID = nil
        currentlySpokenReplyText = nil
        isTTSSpeaking = false
    }

    private func stopTTSIfStillMatching(
        expectedTurnGeneration: UInt64,
        expectedTTSGeneration: UInt64,
        expectedPlaybackID: UUID?
    ) async {
        guard turnGeneration == expectedTurnGeneration,
              ttsPlaybackGeneration == expectedTTSGeneration else {
            return
        }
        cancelLocalTTSStateSynchronously()
        if let expectedPlaybackID, let speechOutput {
            _ = await speechOutput.stopSpeakingImmediately(matchingUtteranceID: expectedPlaybackID)
        }
        guard turnGeneration == expectedTurnGeneration,
              ttsPlaybackGeneration == expectedTTSGeneration else {
            return
        }
        await audioController.stopSpeakingImmediately()
    }

    private func stopAllTTSImmediately() async {
        cancelLocalTTSStateSynchronously()
        if let speechOutput {
            _ = await speechOutput.stopSpeakingImmediately()
        }
        await audioController.stopSpeakingImmediately()
    }

    private func ensureMicrophoneAuthorizedForVoiceActivation(
        isUserInitiated: Bool,
        expectedActivationGeneration: UInt64? = nil,
        expectedStopBarrier: StopBarrierSnapshot? = nil,
        stateGuard: VoiceActivationStateGuard? = nil
    ) async -> Bool {
        let currentAuth = permissionMonitor.microphoneAuthorizationState()
        refreshCachedPermissions()

        switch currentAuth {
        case .authorized:
            guard permissionMonitor.preflightVoiceListening().isGranted else {
                if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                    return false
                }
                if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                    return false
                }
                let canWritePauseState = canStillTransitionVoiceActivationState(stateGuard, forFailure: true)
                voiceListeningIntentActive = false
                activeSpeechInputSessionID = nil
                activeSpeechInputSessionReady = false
                activeSpeechInputSessionLocale = nil
                activeAudioControllerLocale = nil
                activeSpeechInputSessionRequiresLocaleReconcile = false
                activeVoiceSessionStopBarrier = nil
                pendingVoiceLocaleSwitchOnListening = nil
                if canWritePauseState {
                    desiredModalityAfterPermissionGrant = .voice
                    state = .paused(.permissionRevoked(.microphone))
                }
                await stopLingeringVoiceResourcesOnPreStartFailure(
                    expectedGeneration: expectedActivationGeneration ?? voiceActivationGeneration,
                    expectedStopBarrier: expectedStopBarrier
                )
                if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                    return false
                }
                if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                    return false
                }
                await syncCaptureSamplingMode()
                if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                    return false
                }
                if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                    return false
                }
                if canWritePauseState {
                    publishProjection()
                }
                return false
            }
            return true

        case .notDetermined:
            if isUserInitiated {
                let granted = await requestMicrophonePermissionIfNotDetermined()
                if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                    return false
                }
                if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                    return false
                }
                if granted && permissionMonitor.preflightVoiceListening().isGranted {
                    return true
                }
            }
            if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                return false
            }
            if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                return false
            }
            let canWritePauseState = canStillTransitionVoiceActivationState(stateGuard, forFailure: true)
            voiceListeningIntentActive = false
            activeSpeechInputSessionID = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = nil
            pendingVoiceLocaleSwitchOnListening = nil
            if canWritePauseState {
                desiredModalityAfterPermissionGrant = .voice
                state = .paused(.permissionRevoked(.microphone))
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: expectedActivationGeneration ?? voiceActivationGeneration,
                expectedStopBarrier: expectedStopBarrier
            )
            if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                return false
            }
            if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                return false
            }
            await syncCaptureSamplingMode()
            if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                return false
            }
            if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                return false
            }
            if canWritePauseState {
                publishProjection()
            }
            return false

        case .denied, .restricted:
            if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                return false
            }
            if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                return false
            }
            let canWritePauseState = canStillTransitionVoiceActivationState(stateGuard, forFailure: true)
            voiceListeningIntentActive = false
            activeSpeechInputSessionID = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = nil
            pendingVoiceLocaleSwitchOnListening = nil
            if canWritePauseState {
                desiredModalityAfterPermissionGrant = .voice
                state = .paused(.permissionRevoked(.microphone))
            }
            await stopLingeringVoiceResourcesOnPreStartFailure(
                expectedGeneration: expectedActivationGeneration ?? voiceActivationGeneration,
                expectedStopBarrier: expectedStopBarrier
            )
            if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                return false
            }
            if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                return false
            }
            await syncCaptureSamplingMode()
            if let expectedActivationGeneration, voiceActivationGeneration != expectedActivationGeneration {
                return false
            }
            if let expectedStopBarrier, !isStopBarrierCurrent(expectedStopBarrier) {
                return false
            }
            if canWritePauseState {
                publishProjection()
            }
            return false
        }
    }

    private struct DetachedVoiceSessionForTeardown: Sendable {
        let voiceGeneration: UInt64
        let sessionIDToStop: UInt64?
    }

    private func beginVoiceSessionTeardownSynchronously() -> DetachedVoiceSessionForTeardown {
        let sessionToStop = activeSpeechInputSessionID ?? lastUnstoppedSpeechInputSessionID
        let myVoiceGen = advanceVoiceActivationGeneration(invalidatingSelf: true)
        voiceListeningIntentActive = false
        activeSpeechInputSessionID = nil
        activeVoiceSessionStopBarrier = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        pendingVoiceLocaleSwitchOnListening = nil
        return DetachedVoiceSessionForTeardown(
            voiceGeneration: myVoiceGen,
            sessionIDToStop: sessionToStop
        )
    }

    private func completeVoiceSessionTeardown(_ detached: DetachedVoiceSessionForTeardown) async {
        if voiceActivationGeneration == detached.voiceGeneration {
            if let speechInput {
                await speechInput.stopListening(cancellingSessionIDsUpTo: detached.voiceGeneration)
            }
            if voiceActivationGeneration == detached.voiceGeneration {
                if let current = lastUnstoppedSpeechInputSessionID, current <= detached.voiceGeneration {
                    lastUnstoppedSpeechInputSessionID = nil
                }
                activeAudioControllerLocale = nil
                await audioController.stopListening()
            }
        } else if detached.sessionIDToStop != nil, let speechInput {
            await speechInput.stopListening(cancellingSessionIDsUpTo: detached.voiceGeneration)
            if let current = lastUnstoppedSpeechInputSessionID, current <= detached.voiceGeneration {
                lastUnstoppedSpeechInputSessionID = nil
            }
            if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                activeAudioControllerLocale = nil
                await audioController.stopListening()
            }
        } else if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
            if let speechInput {
                await speechInput.stopListening(cancellingSessionIDsUpTo: detached.voiceGeneration)
            }
            if !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                if let current = lastUnstoppedSpeechInputSessionID, current <= detached.voiceGeneration {
                    lastUnstoppedSpeechInputSessionID = nil
                }
                activeAudioControllerLocale = nil
                await audioController.stopListening()
            }
        }
    }

    private func stopLingeringVoiceResourcesOnPreStartFailure(
        expectedGeneration: UInt64,
        expectedStopBarrier: StopBarrierSnapshot?
    ) async {
        if let speechInput {
            await speechInput.stopListening(cancellingSessionIDsUpTo: expectedGeneration)
            if let current = lastUnstoppedSpeechInputSessionID, current <= expectedGeneration {
                lastUnstoppedSpeechInputSessionID = nil
            }
        }
        let stillMatchesGen = (voiceActivationGeneration == expectedGeneration)
        let stopStillValid = expectedStopBarrier.map { isStopBarrierCurrent($0) } ?? true
        if stillMatchesGen && stopStillValid && !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
            activeAudioControllerLocale = nil
            await audioController.stopListening()
        }
    }

    private func cleanupStaleVoiceActivation(expectedGeneration: UInt64) async {
        let ownsSessionBeingAbandoned = (activeSpeechInputSessionID == expectedGeneration)
        if ownsSessionBeingAbandoned {
            activeSpeechInputSessionID = nil
            activeVoiceSessionStopBarrier = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            speechListeningSessionEpoch &+= 1
        }
        await speechInput?.stopListening(cancellingSessionIDsUpTo: expectedGeneration)
        if let current = lastUnstoppedSpeechInputSessionID, current <= expectedGeneration {
            lastUnstoppedSpeechInputSessionID = nil
        }
        if (!voiceListeningIntentActive || (ownsSessionBeingAbandoned && voiceActivationGeneration == expectedGeneration))
            && activeSpeechInputSessionID == nil {
            activeAudioControllerLocale = nil
            await audioController.stopListening()
        }
    }

    private func abortPreStartVoiceActivationIfDisallowed(
        stateGuard: VoiceActivationStateGuard?,
        expectedActivationGeneration: UInt64,
        expectedStopBarrier: StopBarrierSnapshot
    ) async -> Bool {
        guard !canStillTransitionVoiceActivationState(stateGuard) else {
            return false
        }
        if voiceActivationGeneration == expectedActivationGeneration {
            voiceListeningIntentActive = false
        }
        if let activeID = activeSpeechInputSessionID, activeID <= expectedActivationGeneration {
            activeSpeechInputSessionID = nil
            activeVoiceSessionStopBarrier = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            speechListeningSessionEpoch &+= 1
        }
        await stopLingeringVoiceResourcesOnPreStartFailure(
            expectedGeneration: expectedActivationGeneration,
            expectedStopBarrier: expectedStopBarrier
        )
        await syncCaptureSamplingMode()
        return true
    }

    private func startSpeechInputListeningFailClosed(
        localeIdentifier: String,
        expectedActivationGeneration: UInt64,
        expectedStopBarrier: StopBarrierSnapshot? = nil,
        stateGuard: VoiceActivationStateGuard? = nil
    ) async -> Bool {
        let sessionBarrier = expectedStopBarrier ?? currentStopBarrier()
        let stopStillValid = {
            self.isStopBarrierCurrent(sessionBarrier)
                && !self.hasPendingOrInFlightHardStop(upTo: sessionBarrier)
        }
        guard let speechInput else {
            guard voiceActivationGeneration == expectedActivationGeneration,
                  voiceListeningIntentActive,
                  stopStillValid() else {
                return false
            }
            if await abortPreStartVoiceActivationIfDisallowed(
                stateGuard: stateGuard,
                expectedActivationGeneration: expectedActivationGeneration,
                expectedStopBarrier: sessionBarrier
            ) {
                return false
            }
            activeSpeechInputSessionID = expectedActivationGeneration
            activeSpeechInputSessionReady = true
            activeSpeechInputSessionLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(localeIdentifier)
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = sessionBarrier
            speechListeningSessionEpoch &+= 1
            return true
        }

        guard voiceActivationGeneration == expectedActivationGeneration,
              voiceListeningIntentActive,
              stopStillValid() else {
            return false
        }
        if await abortPreStartVoiceActivationIfDisallowed(
            stateGuard: stateGuard,
            expectedActivationGeneration: expectedActivationGeneration,
            expectedStopBarrier: sessionBarrier
        ) {
            return false
        }
        let mode = await speechInput.captureMode()
        guard voiceActivationGeneration == expectedActivationGeneration,
              voiceListeningIntentActive,
              stopStillValid() else {
            return false
        }
        if await abortPreStartVoiceActivationIfDisallowed(
            stateGuard: stateGuard,
            expectedActivationGeneration: expectedActivationGeneration,
            expectedStopBarrier: sessionBarrier
        ) {
            return false
        }
        if mode == .liveMicrophone && !permissionMonitor.hasAudioInputDevice() {
            await handleSpeechInputFailure(
                .noAudioInputDevice,
                expectedActivationGeneration: expectedActivationGeneration,
                stateGuard: stateGuard
            )
            return false
        }

        do {
            await speechInput.setMicrophoneMuted(false)
            guard voiceActivationGeneration == expectedActivationGeneration,
                  voiceListeningIntentActive,
                  stopStillValid() else {
                await speechInput.stopListening(cancellingSessionIDsUpTo: expectedActivationGeneration)
                if let current = lastUnstoppedSpeechInputSessionID, current <= expectedActivationGeneration {
                    lastUnstoppedSpeechInputSessionID = nil
                }
                return false
            }
            if await abortPreStartVoiceActivationIfDisallowed(
                stateGuard: stateGuard,
                expectedActivationGeneration: expectedActivationGeneration,
                expectedStopBarrier: sessionBarrier
            ) {
                return false
            }
            activeSpeechInputSessionID = expectedActivationGeneration
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            lastUnstoppedSpeechInputSessionID = expectedActivationGeneration
            activeVoiceSessionStopBarrier = sessionBarrier
            speechListeningSessionEpoch &+= 1
            let started = try await speechInput.startListening(
                localeIdentifier: localeIdentifier,
                listeningSessionID: expectedActivationGeneration
            )
            let canStillTransition = canStillTransitionVoiceActivationState(stateGuard)
            guard started,
                  canStillTransition,
                  voiceActivationGeneration == expectedActivationGeneration,
                  voiceListeningIntentActive,
                  stopStillValid(),
                  activeSpeechInputSessionID == expectedActivationGeneration else {
                let ownsSessionBeingAbandoned = (activeSpeechInputSessionID == expectedActivationGeneration)
                if ownsSessionBeingAbandoned {
                    activeSpeechInputSessionID = nil
                    activeVoiceSessionStopBarrier = nil
                    activeSpeechInputSessionReady = false
                    activeSpeechInputSessionLocale = nil
                    activeAudioControllerLocale = nil
                    activeSpeechInputSessionRequiresLocaleReconcile = false
                    speechListeningSessionEpoch &+= 1
                }
                if (!started || !canStillTransition) && ownsSessionBeingAbandoned && voiceActivationGeneration == expectedActivationGeneration {
                    voiceListeningIntentActive = false
                }
                await speechInput.stopListening(cancellingSessionIDsUpTo: expectedActivationGeneration)
                if let current = lastUnstoppedSpeechInputSessionID, current <= expectedActivationGeneration {
                    lastUnstoppedSpeechInputSessionID = nil
                }
                if (!voiceListeningIntentActive || (ownsSessionBeingAbandoned && voiceActivationGeneration == expectedActivationGeneration))
                    && activeSpeechInputSessionID == nil {
                    activeAudioControllerLocale = nil
                    await audioController.stopListening()
                }
                if (!started || !canStillTransition) && ownsSessionBeingAbandoned && voiceActivationGeneration == expectedActivationGeneration {
                    let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
                    if correctedPhantomListening {
                        state = restingStateForCurrentModality()
                    }
                    await syncCaptureSamplingMode()
                    if correctedPhantomListening && voiceActivationGeneration == expectedActivationGeneration && stopStillValid() {
                        publishProjection()
                    }
                }
                return false
            }
            activeSpeechInputSessionReady = true
            activeSpeechInputSessionLocale = SpeechReadinessProbe.canonicalLocaleIdentifier(localeIdentifier)
            activeSpeechInputSessionRequiresLocaleReconcile = false
            if lastAudioDiagnosticNotice == SpeechInputFailure.noAudioInputDevice.errorDescription {
                lastAudioDiagnosticNotice = nil
            }
            return true
        } catch let failure as SpeechInputFailure {
            if activeSpeechInputSessionID == expectedActivationGeneration {
                activeSpeechInputSessionID = nil
                activeVoiceSessionStopBarrier = nil
                activeSpeechInputSessionReady = false
                activeSpeechInputSessionLocale = nil
                activeAudioControllerLocale = nil
                activeSpeechInputSessionRequiresLocaleReconcile = false
                speechListeningSessionEpoch &+= 1
            }
            guard voiceActivationGeneration == expectedActivationGeneration, stopStillValid() else {
                return false
            }
            await handleSpeechInputFailure(
                failure,
                expectedActivationGeneration: expectedActivationGeneration,
                stateGuard: stateGuard
            )
            return false
        } catch {
            if activeSpeechInputSessionID == expectedActivationGeneration {
                activeSpeechInputSessionID = nil
                activeVoiceSessionStopBarrier = nil
                activeSpeechInputSessionReady = false
                activeSpeechInputSessionLocale = nil
                activeAudioControllerLocale = nil
                activeSpeechInputSessionRequiresLocaleReconcile = false
                speechListeningSessionEpoch &+= 1
            }
            guard voiceActivationGeneration == expectedActivationGeneration, stopStillValid() else {
                return false
            }
            await handleSpeechInputFailure(
                .engineFailure(error.localizedDescription),
                expectedActivationGeneration: expectedActivationGeneration,
                stateGuard: stateGuard
            )
            return false
        }
    }

    private func handleSpeechInputFailure(
        _ failure: SpeechInputFailure,
        expectedActivationGeneration: UInt64,
        stateGuard: VoiceActivationStateGuard? = nil
    ) async {
        guard voiceActivationGeneration == expectedActivationGeneration else { return }
        let myStopBarrier = currentStopBarrier()
        if !canStillTransitionVoiceActivationState(stateGuard, forFailure: true) {
            let myCleanupGen = advanceVoiceActivationGeneration(invalidatingSelf: true)
            if pendingVoiceActivationContext?.generation == expectedActivationGeneration {
                pendingVoiceActivationContext = nil
            }
            voiceListeningIntentActive = false
            activeSpeechInputSessionID = nil
            activeSpeechInputSessionReady = false
            activeSpeechInputSessionLocale = nil
            activeAudioControllerLocale = nil
            activeSpeechInputSessionRequiresLocaleReconcile = false
            activeVoiceSessionStopBarrier = nil
            pendingVoiceLocaleSwitchOnListening = nil
            if let speechInput {
                await speechInput.stopListening(cancellingSessionIDsUpTo: myCleanupGen)
                if voiceActivationGeneration == myCleanupGen {
                    lastUnstoppedSpeechInputSessionID = nil
                }
            }
            if voiceActivationGeneration == myCleanupGen && !voiceListeningIntentActive && activeSpeechInputSessionID == nil {
                activeAudioControllerLocale = nil
                await audioController.stopListening()
            }
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myCleanupGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return
        }
        let myFailureGen = advanceVoiceActivationGeneration(invalidatingSelf: true)
        let entryFailureStateTransitionGeneration = stateTransitionGeneration
        if pendingVoiceActivationContext?.generation == expectedActivationGeneration {
            pendingVoiceActivationContext = nil
        }
        voiceListeningIntentActive = false
        activeSpeechInputSessionID = nil
        activeSpeechInputSessionReady = false
        activeSpeechInputSessionLocale = nil
        activeAudioControllerLocale = nil
        activeSpeechInputSessionRequiresLocaleReconcile = false
        activeVoiceSessionStopBarrier = nil
        pendingVoiceLocaleSwitchOnListening = nil
        if state == .thinking || state == .acting {
            silentBumpAbortEpoch()
            abortController.setActingState(false)
        }
        turnGeneration &+= 1
        let myFailureTurnGen = turnGeneration
        let outgoingBackend = backend
        let hadComposerHold = composerTypingState.holdsMotor
        composerTypingState = .inactive
        resumeAllComposerHoldWaiters()
        discardAllUnfinalizedAssistantPreviews()
        retireCurrentSpeechSession()
        spawnBackendCancellation(for: outgoingBackend)

        if hadComposerHold {
            await motorExecutor.setComposerMotorHold(false)
            guard voiceActivationGeneration == myFailureGen, isStopBarrierCurrent(myStopBarrier) else { return }
        }
        await clearSpeculativePreviewIfNeeded()
        guard voiceActivationGeneration == myFailureGen, isStopBarrierCurrent(myStopBarrier) else { return }
        if let speechInput {
            await speechInput.stopListening(cancellingSessionIDsUpTo: myFailureGen)
            if voiceActivationGeneration == myFailureGen {
                lastUnstoppedSpeechInputSessionID = nil
            }
            guard voiceActivationGeneration == myFailureGen, isStopBarrierCurrent(myStopBarrier) else { return }
        }
        await audioController.stopListening()
        guard voiceActivationGeneration == myFailureGen, isStopBarrierCurrent(myStopBarrier) else { return }
        await stopAllTTSImmediately()
        guard voiceActivationGeneration == myFailureGen, isStopBarrierCurrent(myStopBarrier) else { return }
        refreshCachedPermissions()

        guard turnGeneration == myFailureTurnGen,
              stateTransitionGeneration == entryFailureStateTransitionGeneration else {
            let correctedPhantomListening = (state == .listening && activeSpeechInputSessionID == nil)
            if correctedPhantomListening {
                state = restingStateForCurrentModality()
            }
            await syncCaptureSamplingMode()
            if correctedPhantomListening && voiceActivationGeneration == myFailureGen && isStopBarrierCurrent(myStopBarrier) {
                publishProjection()
            }
            return
        }

        switch failure {
        case .microphonePermissionDenied:
            desiredModalityAfterPermissionGrant = .voice
            lastAudioDiagnosticNotice = failure.errorDescription
            state = .paused(.permissionRevoked(.microphone))

        case .noAudioInputDevice:
            desiredModalityAfterPermissionGrant = .voice
            lastAudioDiagnosticNotice = failure.errorDescription
            state = .paused(.permissionRevoked(.microphone))

        case .speechPackMissing(let locale):
            let trimmedLocale = locale.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLocale = trimmedLocale.isEmpty ? selectedSpeechLocale : trimmedLocale
            state = .paused(.speechAssetMissing(localeIdentifier: resolvedLocale))

        case .transcriberUnavailable:
            lastAudioDiagnosticNotice = failure.errorDescription
            state = .paused(.speechAssetMissing(localeIdentifier: selectedSpeechLocale))

        case .engineFailure:
            lastAudioDiagnosticNotice = failure.errorDescription
            state = .paused(.speechAssetMissing(localeIdentifier: selectedSpeechLocale))
        }

        let writtenStateGen = stateTransitionGeneration
        await syncCaptureSamplingMode()
        guard voiceActivationGeneration == myFailureGen,
              turnGeneration == myFailureTurnGen,
              stateTransitionGeneration == writtenStateGen,
              isStopBarrierCurrent(myStopBarrier) else { return }
        publishProjection()
    }

    fileprivate func recordIntermediateSpeechInstallProgress(
        _ progress: SpeechLocaleInstallProgress,
        installToken: UUID
    ) {
        let canonical = SpeechReadinessProbe.canonicalLocaleIdentifier(progress.localeIdentifier)
        guard activeSpeechInstallTokensByLocale[canonical] == installToken,
              progress.phase == .downloading else {
            return
        }
        var normalized = progress
        normalized.localeIdentifier = canonical
        speechPackInstallProgressByLocale[canonical] = normalized
        publishProjection()
    }

    private func restoreCustomInstructionsIfNeeded() async {
        guard !hasLoadedInitialCustomInstructions else {
            return
        }
        hasLoadedInitialCustomInstructions = true
        await reloadCustomInstructionsStateFromStore(
            preserveExplicitValidationMessage: false,
            scrubInspector: false
        )
    }

    private func reloadCustomInstructionsStateFromStore(
        preserveExplicitValidationMessage: Bool,
        scrubInspector: Bool
    ) async {
        let expectedRevision = customInstructionRevision
        let entrySnapshotGeneration = customInstructionSnapshotGeneration
        let entryDisclosedGeneration = activeCustomRuleDisclosedGeneration
        let storeSnapshot = await customInstructionStore.loadSnapshot()
        let loadError = storeSnapshot.loadError
        let loadSucceededCleanly = storeSnapshot.loadSucceededCleanly
        let effectiveLoadedRules = loadSucceededCleanly ? storeSnapshot.rules : []
        let budget = CustomInstructionTokenEstimator.evaluateBudget(
            rules: effectiveLoadedRules,
            hardCapTokens: storeSnapshot.hardTokenCap
        )

        guard customInstructionRevision == expectedRevision,
              customInstructionSnapshotGeneration == entrySnapshotGeneration else {
            return
        }
        customInstructionSnapshotGeneration &+= 1
        let committedSnapshotGeneration = customInstructionSnapshotGeneration

        let loadedEnabledSignature = Self.enabledCustomRuleDisclosureSignature(from: effectiveLoadedRules)

        customInstructionRules = effectiveLoadedRules
        customInstructionBudget = budget
        if let loadError {
            if !preserveExplicitValidationMessage
                || customInstructionValidationMessage == nil
                || isCustomInstructionValidationMessageFromLoadError {
                customInstructionValidationMessage = loadError.localizedDescription
                isCustomInstructionValidationMessageFromLoadError = true
            }
        } else if loadSucceededCleanly
            && (!preserveExplicitValidationMessage || isCustomInstructionValidationMessageFromLoadError) {
            customInstructionValidationMessage = nil
            isCustomInstructionValidationMessageFromLoadError = false
        }

        if scrubInspector {
            let enabledFormattedLines = Set(
                effectiveLoadedRules
                    .filter(\.isEnabled)
                    .map(\.formattedPromptRuleLine)
                    .filter { !$0.isEmpty }
            )
            turnInspectorBuffer.scrubInactiveCustomRules(
                retainingActiveFormattedRules: enabledFormattedLines
            )
        }

        if loadSucceededCleanly,
           let disclosedSignature = turnDisclosedEnabledRulesSignature,
           disclosedSignature == loadedEnabledSignature {
            publishProjection()
            return
        }

        let resolvedActiveRules: [String]
        if loadSucceededCleanly {
            resolvedActiveRules = CustomInstructionRuleValidator.resolveActiveRules(
                from: effectiveLoadedRules,
                frontmostBundleID: latestObservationSnapshot?.frontmostBundleID,
                targetBundleIDsInUtterance: []
            )
            .map(\.formattedPromptRuleLine)
            .filter { !$0.isEmpty }
        } else {
            resolvedActiveRules = []
        }
        if activeCustomRuleDisclosedGeneration != entryDisclosedGeneration {
            publishProjection()
            return
        }
        turnDisclosedEnabledRulesSignature = nil
        activeCustomRules = resolvedActiveRules
        activeCustomRuleDisclosedGeneration &+= 1
        let postResolveDisclosedGeneration = activeCustomRuleDisclosedGeneration

        let expectedModelSwitchSeq = modelSwitchSequence
        let expectedModelConfigRev = modelConfigRevision
        let currentBackend = backend
        let liveImageAttached = liveBadgeImageAttached()
        let rawBadge = await currentBackend.provenance(
            activeCustomRuleCount: resolvedActiveRules.count,
            imageAttached: liveImageAttached
        )
        let liveBackendRoute: OllamaRouteDescriptor??
        if let syncBackend = currentBackend as? any OllamaLocalitySynchronizing {
            liveBackendRoute = .some(await syncBackend.ollamaRouteDescriptor())
        } else {
            liveBackendRoute = nil
        }
        guard customInstructionRevision == expectedRevision,
              customInstructionSnapshotGeneration == committedSnapshotGeneration,
              activeCustomRuleDisclosedGeneration == postResolveDisclosedGeneration,
              activeCustomRules.count == resolvedActiveRules.count,
              modelSwitchSequence == expectedModelSwitchSeq,
              modelConfigRevision == expectedModelConfigRev else {
            if customInstructionRevision == expectedRevision
                && customInstructionSnapshotGeneration == committedSnapshotGeneration {
                publishProjection()
            }
            return
        }
        activeBackendOllamaRoute = (currentBackend is any OllamaLocalitySynchronizing) ? liveBackendRoute : nil
        rawProvenanceBadge = rawBadge
        provenanceBadge = enrichProvenanceBadgeWithMergedLocality(
            rawBadge,
            selection: savedModelSelection,
            endpoints: endpointConfigurations,
            imageAttached: liveBadgeImageAttached(),
            backendRouteOverride: liveBackendRoute
        )
        publishProjection()
    }

    private static func extractReferencedTargetBundleIDs(
        utterance: String,
        snapshot: ObservationSnapshot,
        runningApplications: [RunningApplicationDescriptor]
    ) -> Set<String> {
        let normalizedUtterance = normalizeAppLookupToken(utterance)
        guard !normalizedUtterance.isEmpty else {
            return []
        }

        let candidateBundleIDs = Set(
            snapshot.candidates.compactMap { candidate -> String? in
                let trimmed = candidate.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                return trimmed.isEmpty ? nil : trimmed
            }
        )
        guard !candidateBundleIDs.isEmpty else {
            return []
        }

        var matched: Set<String> = []
        for candidateBundle in candidateBundleIDs {
            if normalizedUtterance.contains(candidateBundle) {
                matched.insert(candidateBundle)
                continue
            }
            for app in runningApplications where app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == candidateBundle {
                for rawName in [app.localizedName ?? "", app.bundleDisplayName ?? ""] {
                    let normName = normalizeAppLookupToken(rawName)
                    if normName.count >= 2 && normalizedUtterance.contains(normName) {
                        matched.insert(candidateBundle)
                        break
                    }
                }
            }
        }
        return matched
    }

    private func refreshCachedPermissions() {
        permissionStatuses = permissionMonitor.statuses()
        microphoneAuthorizationState = permissionMonitor.microphoneAuthorizationState()
        hasAudioInputDevice = permissionMonitor.hasAudioInputDevice()
    }

    private func isAcceptingLiveSpeechEvents() -> Bool {
        guard inputModality == .voice,
              !isMicMuted,
              (state == .listening || state == .thinking || state == .acting),
              let sessionBarrier = activeVoiceSessionStopBarrier else {
            return false
        }
        return isStopBarrierCurrent(sessionBarrier)
            && !hasPendingOrInFlightHardStop(upTo: sessionBarrier)
    }

    private func retireCurrentSpeechSession() {
        speechListeningSessionEpoch &+= 1
        speechUtteranceGeneration &+= 1
        speculativeOnsetCaptureTask?.cancel()
        speculativeOnsetCaptureTask = nil
        speculativeOnsetSnapshot = nil
        speculativeOnsetSnapshotFrontmostPID = nil
        speculativeOnsetUtteranceID = nil
        speculativeOnsetRefreshAttemptedForUtteranceID = nil
        speculativeOnsetRefreshAttemptedPID = nil

        if let uncommittedCorrectionID = activeCorrectionUtteranceID {
            markUtteranceRetired(uncommittedCorrectionID)
            activeCorrectionUtteranceID = nil
            activeCorrectionPreEpoch = nil
            activeCorrectionTriggerTicks = nil
            isExecutingMidTaskCorrection = false
            activeTaskGoalSummary = nil
        }

        if let activeID = activeSpeechUtteranceID {
            transcriptStore.upsertVolatileUserText("", turnID: activeID, modality: .voice)
            markUtteranceRetired(activeID)
            activeSpeechUtteranceID = nil
        } else {
            transcriptStore.upsertVolatileUserText("", turnID: nil, modality: .voice)
        }

        for seenID in seenSpeechUtteranceOrder {
            markUtteranceRetired(seenID)
        }
        seenSpeechUtteranceEpochByID.removeAll()
        seenSpeechUtteranceOrder.removeAll()
        speculativeEngine.reset()
    }

    private func registerOrAdvanceSpeechUtteranceGeneration(for utteranceID: UUID) -> UInt64 {
        if let existing = utteranceGenerationByID[utteranceID] {
            return existing
        }
        if let prior = activeSpeechUtteranceID, prior != utteranceID {
            markUtteranceRetired(prior)
        }
        speechUtteranceGeneration &+= 1
        let assigned = speechUtteranceGeneration
        utteranceGenerationByID[utteranceID] = assigned
        utteranceGenerationOrder.append(utteranceID)
        if utteranceGenerationOrder.count > 512 {
            let evicted = utteranceGenerationOrder.removeFirst()
            utteranceGenerationByID.removeValue(forKey: evicted)
        }
        return assigned
    }

    private func isCurrentSpeechUtteranceGeneration(_ utteranceID: UUID, expectedGeneration: UInt64) -> Bool {
        !retiredSpeechUtteranceSet.contains(utteranceID)
            && utteranceGenerationByID[utteranceID] == expectedGeneration
            && expectedGeneration == speechUtteranceGeneration
    }

    private func recordSeenSpeechUtterance(_ utteranceID: UUID, sessionEpoch: UInt64) {
        if seenSpeechUtteranceEpochByID[utteranceID] == nil {
            seenSpeechUtteranceOrder.append(utteranceID)
            if seenSpeechUtteranceOrder.count > 256 {
                let evicted = seenSpeechUtteranceOrder.removeFirst()
                seenSpeechUtteranceEpochByID.removeValue(forKey: evicted)
            }
        }
        seenSpeechUtteranceEpochByID[utteranceID] = sessionEpoch
    }

    private func markUtteranceRetired(_ utteranceID: UUID) {
        if retiredSpeechUtteranceSet.insert(utteranceID).inserted {
            retiredSpeechUtteranceOrder.append(utteranceID)
            if retiredSpeechUtteranceOrder.count > 512 {
                let evicted = retiredSpeechUtteranceOrder.removeFirst()
                retiredSpeechUtteranceSet.remove(evicted)
            }
        }
    }

    private func makeProjectionSnapshot() -> SessionCoordinatorProjection {
        SessionCoordinatorProjection(
            revision: projectionRevision,
            sessionState: state,
            inputModality: inputModality,
            isMicMuted: isMicMuted,
            composerTypingState: composerTypingState,
            actionSpeedProfile: actionSpeedProfile,
            provenanceBadge: provenanceBadge,
            transcriptEntries: transcriptStore.entries,
            turnInspectorEntries: turnInspectorBuffer.entries,
            hasActiveOverlays: hasActiveOverlays,
            activeAnnotations: activeAnnotations,
            hasCompletedInitialOnboarding: hasCompletedInitialOnboarding,
            permissionStatuses: permissionStatuses,
            supportedSpeechLocales: supportedSpeechLocales,
            installedSpeechLocales: installedSpeechLocales,
            selectedSpeechLocale: selectedSpeechLocale,
            hasAudioInputDevice: hasAudioInputDevice,
            lastQuotaOrLimitNotice: lastQuotaOrLimitNotice,
            savedModelSelection: savedModelSelection,
            endpointConfigurations: endpointConfigurations,
            ollamaLocalityStatuses: ollamaLocalityStatuses,
            latestConnectionProbeResults: latestConnectionProbeResults,
            keychainPersistenceMode: keychainPersistenceMode,
            summonShortcut: summonShortcut,
            initialInputModalityPreference: initialInputModalityPreference,
            ttsVoiceIdentifier: ttsVoiceIdentifier,
            ttsRate: ttsRate,
            isTTSMuted: isTTSMuted,
            appearanceMode: appearanceMode,
            hudSnapCorner: hudSnapCorner,
            isEvalJSONLLoggingEnabled: isEvalJSONLLoggingEnabled,
            microphoneAuthorizationState: microphoneAuthorizationState,
            isTTSSpeaking: isTTSSpeaking,
            lastAudioDiagnosticNotice: lastAudioDiagnosticNotice,
            speechPackInstallProgressByLocale: speechPackInstallProgressByLocale,
            activeSpeculativePreviewRing: activeSpeculativePreviewRing,
            customInstructionRules: customInstructionRules,
            customInstructionBudget: customInstructionBudget,
            customInstructionValidationMessage: customInstructionValidationMessage,
            planRevision: planRevision,
            stalePostCorrectionActionCount: stalePostCorrectionActionCount
        )
    }

    private func publishProjection() {
        projectionRevision &+= 1
        guard !projectionContinuations.isEmpty else {
            return
        }
        let snapshot = makeProjectionSnapshot()
        for continuation in projectionContinuations.values {
            continuation.yield(snapshot)
        }
    }

    public static func normalizedTTSRate(_ rate: Float) -> Float {
        guard rate.isFinite else {
            return defaultTTSRate
        }
        return min(max(rate, 0.0), 1.0)
    }

    private static func bcp47LanguageCode(from localeIdentifier: String) -> String {
        let trimmed = localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "ja-JP"
        }
        return trimmed.replacingOccurrences(of: "_", with: "-")
    }
}
