import CoreGraphics
import Foundation
import SkydiveCore
import XCTest
import os

// MARK: - Existential Dynamic-Dispatch Test Doubles (Legacy M1/M2 Default-Extension vs M3 Overriding Conformers)

private struct LegacyM1PermissionCheckerDouble: PermissionChecking {
    let micGranted: Bool
    func isGranted(_ kind: PermissionKind) -> Bool { kind == .microphone ? micGranted : true }
    func hasAudioInputDevice() -> Bool { true }
    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

private final class M3MicrophonePermissionCheckerDouble: PermissionChecking, @unchecked Sendable {
    var micState: MicrophoneAuthorizationState
    var grantResult: Bool
    private(set) var requestAccessCallCount: Int = 0
    init(micState: MicrophoneAuthorizationState, grantResult: Bool) { self.micState = micState; self.grantResult = grantResult }
    func isGranted(_ kind: PermissionKind) -> Bool { kind == .microphone ? (micState == .authorized) : true }
    func hasAudioInputDevice() -> Bool { true }
    func openSystemSettings(for target: SettingsNavigationTarget) {}
    func microphoneAuthorizationState() -> MicrophoneAuthorizationState { micState }
    func requestMicrophoneAccessIfNeeded() async -> Bool {
        requestAccessCallCount += 1
        if micState == .notDetermined { micState = grantResult ? .authorized : .denied }
        return micState == .authorized
    }
}

private actor LegacyM1SpeechAssetManagerDouble: SpeechAssetManaging {
    private(set) var requestedLocales: [String] = []
    func supportedLocales() async -> Set<String> { ["ja_JP", "en_US"] }
    func installedLocales() async -> Set<String> { ["ja_JP"] }
    func requestInstall(locale: String) async throws { requestedLocales.append(locale) }
}

private actor M3ProgressSpeechAssetManagerDouble: SpeechAssetManaging {
    func supportedLocales() async -> Set<String> { ["ja_JP", "en_US"] }
    func installedLocales() async -> Set<String> { ["ja_JP", "en_US"] }
    func requestInstall(locale: String) async throws {}
    func requestInstallWithProgress(locale: String, onProgress: @escaping @Sendable (SpeechLocaleInstallProgress) -> Void) async throws {
        onProgress(SpeechLocaleInstallProgress(localeIdentifier: locale, phase: .downloading, completedBytes: 14_200_000, totalBytes: 48_000_000, fractionCompleted: 0.30))
        onProgress(SpeechLocaleInstallProgress(localeIdentifier: locale, phase: .installed, completedBytes: 48_000_000, totalBytes: 48_000_000, fractionCompleted: 1.0))
    }
}

private actor FakeSpeechInputControllerDouble: SpeechInputControlling {
    nonisolated let events: AsyncStream<SpeechInputEvent>
    private let continuation: AsyncStream<SpeechInputEvent>.Continuation
    private var mode: SpeechInputCaptureMode = .pcmEvaluationOnly
    private var listening = false
    private var controlGeneration: UInt64 = 0
    private var activeListeningSessionID: UInt64 = 0
    private var highestCancelledListeningSessionIDWatermark: UInt64 = 0
    private var highestActiveStopListeningSessionIDWatermark: UInt64 = 0
    private let synchronousCancellationWatermarkLock = OSAllocatedUnfairLock<(cancelled: UInt64, activeStop: UInt64)>(
        initialState: (cancelled: 0, activeStop: 0)
    )
    private var highestAcceptedExplicitListeningSessionID: UInt64 = 0
    private var activeSessionIsExplicit: Bool = false
    private var activeAnonymousCutoffFloor: UInt64? = nil
    private var muted = false

    init() {
        let (stream, cont) = AsyncStream.makeStream(of: SpeechInputEvent.self)
        self.events = stream
        self.continuation = cont
    }

    nonisolated func invalidateListeningSessionsSynchronously(upTo maxSessionID: UInt64) {
        synchronousCancellationWatermarkLock.withLock { state in
            if maxSessionID > state.cancelled {
                state.cancelled = maxSessionID
            }
            if maxSessionID > state.activeStop {
                state.activeStop = maxSessionID
            }
        }
    }

    private func syncCancellationWatermarkFromLock() {
        let syncState = synchronousCancellationWatermarkLock.withLock { $0 }
        if syncState.cancelled > highestCancelledListeningSessionIDWatermark {
            highestCancelledListeningSessionIDWatermark = syncState.cancelled
        }
        if syncState.activeStop > highestActiveStopListeningSessionIDWatermark {
            highestActiveStopListeningSessionIDWatermark = syncState.activeStop
        }
    }

    func captureMode() async -> SpeechInputCaptureMode { mode }
    func setCaptureMode(_ mode: SpeechInputCaptureMode) async { self.mode = mode }
    func liveMicrophoneChunkCount() async -> UInt64 { 0 }
    func isListening() async -> Bool { listening }
    @discardableResult
    func startListening(localeIdentifier: String, listeningSessionID: UInt64) async throws -> Bool {
        syncCancellationWatermarkFromLock()
        let anonymousFloor: UInt64?
        if listeningSessionID > 0 {
            guard listeningSessionID > highestCancelledListeningSessionIDWatermark,
                  listeningSessionID > highestAcceptedExplicitListeningSessionID else {
                return false
            }
            highestAcceptedExplicitListeningSessionID = listeningSessionID
            anonymousFloor = nil
        } else {
            anonymousFloor = highestActiveStopListeningSessionIDWatermark
        }
        controlGeneration &+= 1
        let resolvedSessionID: UInt64 = (listeningSessionID > 0) ? listeningSessionID : 0
        listening = true
        activeSessionIsExplicit = (listeningSessionID > 0)
        activeAnonymousCutoffFloor = anonymousFloor
        activeListeningSessionID = resolvedSessionID
        return true
    }
    func stopListening() async {
        controlGeneration &+= 1
        listening = false
        activeListeningSessionID = 0
        activeSessionIsExplicit = false
        activeAnonymousCutoffFloor = nil
    }
    func stopListening(cancellingSessionIDsUpTo maxSessionID: UInt64) async {
        invalidateListeningSessionsSynchronously(upTo: maxSessionID)
        syncCancellationWatermarkFromLock()
        let activeProtected: Bool
        if activeSessionIsExplicit {
            activeProtected = (activeListeningSessionID > maxSessionID)
        } else if let floor = activeAnonymousCutoffFloor {
            activeProtected = (floor >= maxSessionID)
        } else {
            activeProtected = false
        }
        guard !activeProtected else { return }
        let hasAnythingToStop = listening
            || activeListeningSessionID > 0
            || activeAnonymousCutoffFloor != nil
        guard hasAnythingToStop else { return }
        await stopListening()
    }
    func stopListening(ifMatchingSessionID sessionID: UInt64) async {
        guard sessionID > 0 else { return }
        synchronousCancellationWatermarkLock.withLock { state in
            if sessionID > state.cancelled {
                state.cancelled = sessionID
            }
        }
        syncCancellationWatermarkFromLock()
        guard activeSessionIsExplicit && activeListeningSessionID == sessionID else { return }
        await stopListening()
    }
    func setMicrophoneMuted(_ isMuted: Bool) async { muted = isMuted }
    func feedPCMChunks(_ request: PCMChunkFeedRequest) async throws -> SpeechFeedSummary {
        continuation.yield(
            .speechStarted(
                utteranceID: request.utteranceID,
                localeIdentifier: request.localeIdentifier,
                atContinuousTicks: 100,
                listeningSessionID: activeListeningSessionID
            )
        )
        return SpeechFeedSummary(
            utteranceID: request.utteranceID, localeIdentifier: request.localeIdentifier, speechStartContinuousTicks: 100,
            clause1EndContinuousTicks: 950, feedCompletedContinuousTicks: 1_800, firstVolatileContinuousTicks: 1_100,
            finalResultContinuousTicks: 1_920, volatileEmissionCount: 4, finalTranscript: "テストメモ"
        )
    }
}

private actor FakeSpeechOutputControllerDouble: SpeechOutputControlling {
    private var speaking = false
    private var muted = false
    private var activeUtteranceID: UUID?
    private var cancelledUtteranceIDs: Set<UUID> = []
    private var lastCutoffNs: UInt64?

    func isSpeaking() async -> Bool { speaking }
    func configurePreferences(voiceIdentifier: String?, normalizedRate: Float, isMuted: Bool) async { self.muted = isMuted }
    func speak(_ request: TTSUtteranceRequest, abortToken: AbortToken) async -> TTSPlaybackOutcome {
        if muted || request.rawReplyText.isEmpty { return .skippedEmptyOrMuted }
        if cancelledUtteranceIDs.contains(request.utteranceID) {
            return .stoppedImmediately(spokenText: request.rawReplyText, cutoffLatencyNanoseconds: 0)
        }
        if abortToken.isAborted {
            lastCutoffNs = 4_000_000
            return .stoppedImmediately(spokenText: request.rawReplyText, cutoffLatencyNanoseconds: 4_000_000)
        }
        speaking = true
        activeUtteranceID = request.utteranceID
        return .completed(spokenText: request.rawReplyText, durationNanoseconds: 240_000_000)
    }
    func stopSpeakingImmediately() async -> UInt64 {
        speaking = false
        activeUtteranceID = nil
        lastCutoffNs = 3_500_000
        return 3_500_000
    }
    func stopSpeakingImmediately(matchingUtteranceID utteranceID: UUID) async -> UInt64 {
        cancelledUtteranceIDs.insert(utteranceID)
        guard speaking, activeUtteranceID == utteranceID else {
            return 0
        }
        return await stopSpeakingImmediately()
    }
    func lastCutoffLatencyNanoseconds() async -> UInt64? { lastCutoffNs }
}

private actor FakeCustomInstructionStoreDouble: CustomInstructionStoring {
    private var rules: [CustomInstructionRule] = []
    func loadRules() async throws -> [CustomInstructionRule] { rules }
    func lastLoadError() async -> CustomInstructionValidationError? { nil }
    func currentBudget() async throws -> CustomInstructionBudgetSnapshot { CustomInstructionTokenEstimator.evaluateBudget(rules: rules) }
    func createRule(scope: CustomInstructionScope, appDisplayName: String?, instructionText: String, isEnabled: Bool) async throws -> CustomInstructionRule {
        let candidate = CustomInstructionRule(scope: scope, appDisplayName: appDisplayName, instructionText: instructionText, isEnabled: isEnabled, sortOrder: rules.count)
        let projected = CustomInstructionTokenEstimator.evaluateBudget(rules: rules + [candidate])
        guard projected.isWithinBudget else {
            throw CustomInstructionValidationError.tokenBudgetExceeded(projectedTokens: projected.enabledTotalTokens, capTokens: projected.hardCapTokens)
        }
        rules.append(candidate)
        return candidate
    }
    func updateRule(_ updated: CustomInstructionRule) async throws -> CustomInstructionRule {
        guard let idx = rules.firstIndex(where: { $0.id == updated.id }) else { throw CustomInstructionValidationError.ruleNotFound(updated.id) }
        rules[idx] = updated
        return updated
    }
    func deleteRule(id: UUID) async throws { rules.removeAll { $0.id == id } }
    func reorderRules(orderedIDs: [UUID]) async throws -> [CustomInstructionRule] {
        rules = orderedIDs.enumerated().compactMap { idx, id in
            guard var found = rules.first(where: { $0.id == id }) else { return nil }
            found.sortOrder = idx
            return found
        }
        return rules
    }
    func setRuleEnabled(id: UUID, isEnabled: Bool) async throws -> CustomInstructionRule {
        guard let idx = rules.firstIndex(where: { $0.id == id }) else { throw CustomInstructionValidationError.ruleNotFound(id) }
        rules[idx].isEnabled = isEnabled
        return rules[idx]
    }
    func resolveActivePromptRules(frontmostBundleID: String?, targetBundleIDsInUtterance: Set<String>) async throws -> [CustomInstructionRule] {
        rules.filter { rule in
            guard rule.isEnabled else { return false }
            switch rule.scope {
            case .allApps: return true
            case .perApp(let bundleID): return bundleID == frontmostBundleID || targetBundleIDsInUtterance.contains(bundleID)
            }
        }
    }
}

private struct FakeRunningApplicationResolverDouble: RunningApplicationResolving {
    let apps: [RunningApplicationDescriptor]
    func runningRegularApplications() -> [RunningApplicationDescriptor] { apps }
}

@MainActor
private final class LegacyM2OverlayPresenterDouble: OverlayPresenting {
    var activeAnnotations: [ResolvedAnnotationItem] = []
    var overlayWindowIDs: Set<UInt32> = [701]
    var onUserDismissedAnnotation: ((String, [ResolvedAnnotationItem]) -> Void)?
    func present(annotations: [AnnotationSpec], against snapshot: ObservationSnapshot, appearanceMode: AppearanceMode) -> [ResolvedAnnotationItem] { [] }
    func dismissAnnotation(id: String) {}
    func clearAll() { activeAnnotations.removeAll() }
}

@MainActor
private final class M3SpeculativeOverlayPresenterDouble: OverlayPresenting {
    var activeAnnotations: [ResolvedAnnotationItem] = []
    var overlayWindowIDs: Set<UInt32> = [702]
    var onUserDismissedAnnotation: ((String, [ResolvedAnnotationItem]) -> Void)?
    private(set) var speculativePreviewRing: SpeculativePreviewRing?
    func present(annotations: [AnnotationSpec], against snapshot: ObservationSnapshot, appearanceMode: AppearanceMode) -> [ResolvedAnnotationItem] { [] }
    func dismissAnnotation(id: String) {}
    func clearAll() { activeAnnotations.removeAll() }
    @discardableResult
    func setSpeculativePreview(_ target: SpeculativePreviewTarget?, appearanceMode: AppearanceMode) -> SpeculativePreviewRing? {
        guard let target else { speculativePreviewRing = nil; return nil }
        let ring = SpeculativePreviewRing(
            utteranceID: target.utteranceID, snapshotEpoch: target.snapshotEpoch, candidateID: target.candidateID, displayID: 1,
            anchorRectQuartzPt: target.anchorRectQuartzPt, highlightRectQuartzPt: target.highlightRectQuartzPt,
            badgeRectQuartzPt: CGRect(x: target.highlightRectQuartzPt.minX, y: target.highlightRectQuartzPt.minY - 20, width: 58, height: 18),
            matchedTerm: target.matchedTerm, renderedAtContinuousTicks: target.matchedAtContinuousTicks + 10
        )
        speculativePreviewRing = ring
        return ring
    }
}

@MainActor
private final class LegacyM1SessionCoordinatorDouble: SessionCoordinating {
    var sessionState: SessionState = .idle; var inputModality: InputModality = .text
    var actionSpeedProfile: ActionSpeedProfile = .balanced; var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    var transcriptEntries: [TranscriptEntry] = []; var turnInspectorEntries: [TurnInspectorEntry] = []
    var isTurnInspectorPresented = false; var hasActiveOverlays = false; var hasCompletedInitialOnboarding = true
    var permissionStatuses: [PermissionKind: Bool] = [:]
    var supportedSpeechLocales: Set<String> = ["ja_JP", "en_US"]; var installedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var selectedSpeechLocale = "ja_JP"; var hasAudioInputDevice = true
    var savedModelSelection: SavedModelSelection = .appleFoundationModels; var endpointConfigurations: [EndpointConfiguration] = []
    var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]; var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain; var lastQuotaOrLimitNotice: String?
    var summonShortcut: KeyboardShortcutSpec = .defaultControlSpace; var initialInputModalityPreference: InputModality = .text
    var ttsVoiceIdentifier: String?; var ttsRate: Float = 0.5; var isTTSMuted = false
    var appearanceMode: AppearanceMode = .dark; var hudSnapCorner: HUDSnapCorner = .topCenter
    var isEvalJSONLLoggingEnabled = false; var onOpenSettingsTab: ((SettingsTabID) -> Void)?

    func submitUserText(_ text: String) {}; func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}
    func toggleInputModality() {}; func setMicMuted(_ muted: Bool) {}; func setActionSpeedProfile(_ profile: ActionSpeedProfile) {}
    func stopSession() {}; func resumeSession() {}; func resumeTaskOnlyMuted() {}; func clearAnnotations() {}
    func handleInlineControl(_ control: InlineControlID) {}; func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}; func requestSpeechPackInstall(locale: String) {}
    func startWithTextOnly() {}; func selectModel(_ selection: SavedModelSelection) {}
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {}; func acknowledgeExternalRoute(for endpointID: UUID) {}
    func testConnectionAndCapabilities(for endpointID: UUID) {}; func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) {}
    func setInitialInputModalityPreference(_ modality: InputModality) {}; func setSelectedSpeechLocale(_ locale: String) {}
    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {}; func setAppearanceMode(_ mode: AppearanceMode) {}
    func setHUDSnapCorner(_ corner: HUDSnapCorner) {}; func clearTurnInspector() {}; func setEvalJSONLLoggingEnabled(_ enabled: Bool) {}
}

@MainActor
private final class M3SessionCoordinatorDouble: SessionCoordinating {
    var sessionState: SessionState = .idle; var inputModality: InputModality = .text
    var actionSpeedProfile: ActionSpeedProfile = .balanced; var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    var transcriptEntries: [TranscriptEntry] = []; var turnInspectorEntries: [TurnInspectorEntry] = []
    var isTurnInspectorPresented = false; var hasActiveOverlays = false; var hasCompletedInitialOnboarding = true
    var permissionStatuses: [PermissionKind: Bool] = [.microphone: false]
    var supportedSpeechLocales: Set<String> = ["ja_JP", "en_US"]; var installedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var selectedSpeechLocale = "ja_JP"; var hasAudioInputDevice = true
    var savedModelSelection: SavedModelSelection = .appleFoundationModels; var endpointConfigurations: [EndpointConfiguration] = []
    var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]; var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain; var lastQuotaOrLimitNotice: String?
    var summonShortcut: KeyboardShortcutSpec = .defaultControlSpace; var initialInputModalityPreference: InputModality = .text
    var ttsVoiceIdentifier: String?; var ttsRate: Float = 0.5; var isTTSMuted = false
    var appearanceMode: AppearanceMode = .dark; var hudSnapCorner: HUDSnapCorner = .topCenter
    var isEvalJSONLLoggingEnabled = false; var onOpenSettingsTab: ((SettingsTabID) -> Void)?

    var microphoneAuthorizationState: MicrophoneAuthorizationState = .notDetermined
    var isMicMuted = false
    var isTTSSpeaking = true
    var lastAudioDiagnosticNotice: String? = "Synthesizer ready"
    var speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    var activeSpeculativePreviewRing: SpeculativePreviewRing?
    var customInstructionRules: [CustomInstructionRule] = []
    var customInstructionBudget: CustomInstructionBudgetSnapshot = .empty
    var customInstructionValidationMessage: String? = "Budget check"
    var planRevision: UInt64 = 3
    var stalePostCorrectionActionCount = 1

    private(set) var micRequestCount = 0
    private(set) var voiceEvalActivationCount = 0
    private(set) var textEvalActivationCount = 0
    private(set) var overrideInstallCount = 0
    private(set) var flushCount = 0

    func requestMicrophonePermissionIfNotDetermined() async -> Bool {
        micRequestCount += 1
        if microphoneAuthorizationState == .notDetermined {
            microphoneAuthorizationState = .authorized
            permissionStatuses[.microphone] = true
        }
        return microphoneAuthorizationState == .authorized
    }
    func createCustomInstruction(scope: CustomInstructionScope, appDisplayName: String?, instructionText: String, isEnabled: Bool) {
        customInstructionRules.append(CustomInstructionRule(scope: scope, appDisplayName: appDisplayName, instructionText: instructionText, isEnabled: isEnabled, sortOrder: customInstructionRules.count))
        customInstructionBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: customInstructionRules)
    }
    func updateCustomInstruction(_ rule: CustomInstructionRule) {
        if let idx = customInstructionRules.firstIndex(where: { $0.id == rule.id }) {
            customInstructionRules[idx] = rule
            customInstructionBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: customInstructionRules)
        }
    }
    func deleteCustomInstruction(id: UUID) {
        customInstructionRules.removeAll { $0.id == id }
        customInstructionBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: customInstructionRules)
    }
    func reorderCustomInstructions(orderedIDs: [UUID]) {
        customInstructionRules = orderedIDs.compactMap { id in customInstructionRules.first { $0.id == id } }
    }
    func setCustomInstructionEnabled(id: UUID, isEnabled: Bool) {
        if let idx = customInstructionRules.firstIndex(where: { $0.id == id }) {
            customInstructionRules[idx].isEnabled = isEnabled
            customInstructionBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: customInstructionRules)
        }
    }
    func dismissCustomInstructionValidationMessage() { customInstructionValidationMessage = nil }
    func activateVoiceListeningForEvaluation() async { voiceEvalActivationCount += 1; inputModality = .voice; sessionState = .listening }
    func activateTextModeForEvaluation() async { textEvalActivationCount += 1; inputModality = .text; sessionState = .idle }
    func setSpeechAssetManagerOverrideForTesting(_ override: (any SpeechAssetManaging)?) async { overrideInstallCount += 1 }
    func flushPendingCoordinatorCommands() async { flushCount += 1 }

    func submitUserText(_ text: String) {}; func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}
    func toggleInputModality() {}; func setMicMuted(_ muted: Bool) { isMicMuted = muted }; func setActionSpeedProfile(_ profile: ActionSpeedProfile) {}
    func stopSession() {}; func resumeSession() {}; func resumeTaskOnlyMuted() {}; func clearAnnotations() {}
    func handleInlineControl(_ control: InlineControlID) {}; func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}; func requestSpeechPackInstall(locale: String) {}
    func startWithTextOnly() {}; func selectModel(_ selection: SavedModelSelection) {}
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {}; func acknowledgeExternalRoute(for endpointID: UUID) {}
    func testConnectionAndCapabilities(for endpointID: UUID) {}; func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) {}
    func setInitialInputModalityPreference(_ modality: InputModality) {}; func setSelectedSpeechLocale(_ locale: String) {}
    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {}; func setAppearanceMode(_ mode: AppearanceMode) {}
    func setHUDSnapCorner(_ corner: HUDSnapCorner) {}; func clearTurnInspector() {}; func setEvalJSONLLoggingEnabled(_ enabled: Bool) {}
}

private final class LockedPhaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [SpeechInstallPhase] = []
    func append(_ phase: SpeechInstallPhase) { lock.lock(); phases.append(phase); lock.unlock() }
    func values() -> [SpeechInstallPhase] { lock.lock(); defer { lock.unlock() }; return phases }
}

// MARK: - VoiceAndCustomInstructionContractsTests

final class VoiceAndCustomInstructionContractsTests: XCTestCase {
    func testSettingsTabIDMatchesExactDesignSection6_5FiveTabOrder() throws {
        let expected: [SettingsTabID] = [
            .permissionsAndReadiness, .modelsAndAccounts, .interactionAndSpeed, .customInstructions, .appearanceAndPrivacy
        ]
        XCTAssertEqual(SettingsTabID.allCases, expected)
        XCTAssertEqual(
            SettingsTabID.allCases.map(\.title),
            ["Permissions & Readiness", "Models & Accounts", "Interaction & Speed", "Custom Instructions", "Appearance & Privacy"]
        )
        XCTAssertEqual(try JSONDecoder().decode([SettingsTabID].self, from: JSONEncoder().encode(SettingsTabID.allCases)), expected)
    }

    func testCustomInstructionTokenEstimatorEnforces200TokenHardCapAndSingleLineRuleFormatting() {
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateTextTokens(""), 0)
        XCTAssertEqual(CustomInstructionRule.hardTokenBudgetCap, 200)
        XCTAssertEqual(CustomInstructionRule.maxInstructionUTF8Bytes, 4_096)

        let globalRule = CustomInstructionRule(scope: .allApps, instructionText: "  Default note app\n\tis   SkydiveNoteFixtureA  \r\n")
        XCTAssertEqual(globalRule.formattedPromptRuleLine, "[Global] Default note app is SkydiveNoteFixtureA")
        XCTAssertTrue(globalRule.scope.isAllApps)
        XCTAssertNil(globalRule.scope.bundleIdentifier)
        XCTAssertEqual(globalRule.scope.displayLabel, "All Apps")

        let perAppRule = CustomInstructionRule(
            scope: .perApp(bundleIdentifier: "app.skydive.chart-fixture"),
            appDisplayName: "SkydiveChartFixture",
            instructionText: "Place chart legends on the\ntop unless specified"
        )
        XCTAssertEqual(perAppRule.formattedPromptRuleLine, "[Per-App: app.skydive.chart-fixture] Place chart legends on the top unless specified")
        XCTAssertFalse(perAppRule.scope.isAllApps)
        XCTAssertEqual(perAppRule.scope.bundleIdentifier, "app.skydive.chart-fixture")
        XCTAssertEqual(perAppRule.scope.displayLabel, "Per-App (app.skydive.chart-fixture)")

        let whitespaceRule = CustomInstructionRule(scope: .allApps, instructionText: "  \n\t  ")
        XCTAssertEqual(whitespaceRule.formattedPromptRuleLine, "")
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateRuleCostTokens(whitespaceRule), 0)

        // Pinned M3_PLAN §5.3.4 / §8.3 ASCII overflow fixture: 836 raw chars -> 844 formatted UTF-8 bytes -> 228 tokens (224 bare).
        let pinnedASCIIText = String(repeating: "Prefer concise ISO-8601 chart labels; ", count: 22)
        XCTAssertEqual(pinnedASCIIText.count, 836)
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateTextTokens(pinnedASCIIText), 224)
        let pinnedASCIIRule = CustomInstructionRule(scope: .allApps, instructionText: pinnedASCIIText)
        XCTAssertEqual(pinnedASCIIRule.formattedPromptRuleLine.utf8.count, 844)
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateRuleCostTokens(pinnedASCIIRule), 228)

        // Pinned M3_PLAN §5.3.4 / §8.3 CJK overflow fixture: 210 CJK chars -> 630 raw / 639 formatted UTF-8 bytes -> 246 tokens.
        let pinnedCJKText = String(repeating: "凡例設定確認テスト項目", count: 19) + "凡"
        XCTAssertEqual(pinnedCJKText.count, 210)
        XCTAssertEqual(pinnedCJKText.utf8.count, 630)
        let pinnedCJKRule = CustomInstructionRule(scope: .allApps, instructionText: pinnedCJKText)
        XCTAssertEqual(pinnedCJKRule.formattedPromptRuleLine.utf8.count, 639)
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateRuleCostTokens(pinnedCJKRule), 246)

        var disabledOverflow = pinnedCJKRule
        disabledOverflow.isEnabled = false
        let withinBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: [globalRule, perAppRule, disabledOverflow])
        XCTAssertEqual(withinBudget.hardCapTokens, 200)
        XCTAssertEqual(withinBudget.enabledRuleCount, 2)
        XCTAssertEqual(withinBudget.totalRuleCount, 3)
        XCTAssertTrue(withinBudget.isWithinBudget)
        XCTAssertEqual(withinBudget.perRuleTokenCosts[disabledOverflow.id], 246)
        XCTAssertEqual(withinBudget.formattedMeterLabel, "\(withinBudget.enabledTotalTokens) / 200 tokens")
        XCTAssertEqual(withinBudget.remainingTokens, 200 - withinBudget.enabledTotalTokens)

        let exceededBudget = CustomInstructionTokenEstimator.evaluateBudget(rules: [pinnedASCIIRule])
        XCTAssertFalse(exceededBudget.isWithinBudget)
        XCTAssertEqual(exceededBudget.enabledTotalTokens, 228)
        XCTAssertEqual(exceededBudget.remainingTokens, 0)

        let overflowErr = CustomInstructionValidationError.tokenBudgetExceeded(projectedTokens: 228, capTokens: 200)
        XCTAssertEqual(overflowErr.errorDescription, "Custom instruction budget exceeded (228 / 200 tokens). Shorten or disable rules before saving.")
        XCTAssertTrue(CustomInstructionValidationError.prohibitedSecretLiteralDetected(category: "api_key_sk").errorDescription?.contains("api_key_sk") == true)
    }

    func testSpeculativePreviewGeometryGuaranteesIoUAtLeast065Across1x1_6x6_8x8_10x10_12x12_12_5x12_5AndRejectsZeroArea() throws {
        XCTAssertEqual(SpeculativePreviewGeometry.minimumRequiredPreviewIoU, 0.65)
        for (w, h) in [(1, 1), (6, 6), (8, 8), (10, 10), (12, 12), (12.5, 12.5), (50, 50), (200, 44)] as [(CGFloat, CGFloat)] {
            let anchor = CGRect(x: -320, y: 140, width: w, height: h)
            let highlight = try XCTUnwrap(SpeculativePreviewGeometry.clampedHighlightRect(forAnchorQuartzPt: anchor))
            XCTAssertGreaterThanOrEqual(SpeculativePreviewGeometry.intersectionOverUnion(highlight, anchor), 0.65)
            let target = try XCTUnwrap(SpeculativePreviewTarget(
                utteranceID: UUID(), snapshotEpoch: 7, candidateID: "#e1", anchorRectQuartzPt: anchor, matchedTerm: "テストメモ", matchedAtContinuousTicks: 500
            ))
            XCTAssertEqual(target.highlightRectQuartzPt, highlight)
        }

        let validAnchor = CGRect(x: 100, y: 100, width: 40, height: 24)
        XCTAssertNil(SpeculativePreviewTarget(
            utteranceID: UUID(), snapshotEpoch: 1, candidateID: "#e2", anchorRectQuartzPt: validAnchor,
            highlightRectQuartzPt: validAnchor.insetBy(dx: -20, dy: -20), matchedTerm: "凡例", matchedAtContinuousTicks: 100
        ))

        for bad in [.zero, .null, .infinite, CGRect(x: 10, y: 10, width: 0, height: 24), CGRect(x: 10, y: 10, width: 24, height: 0),
                    CGRect(x: 10, y: 10, width: -12, height: 24), CGRect(x: 10, y: 10, width: 12, height: -24), CGRect(x: CGFloat.nan, y: 10, width: 20, height: 20)] {
            XCTAssertNil(SpeculativePreviewGeometry.clampedHighlightRect(forAnchorQuartzPt: bad))
            XCTAssertEqual(SpeculativePreviewGeometry.intersectionOverUnion(bad, validAnchor), 0.0)
            XCTAssertNil(SpeculativePreviewTarget(utteranceID: UUID(), snapshotEpoch: 1, candidateID: "#e1", anchorRectQuartzPt: bad, matchedTerm: "x", matchedAtContinuousTicks: 1))
        }
    }

    func testSpeechLocaleInstallProgressByteFormattingAndClamping() {
        let negative = SpeechLocaleInstallProgress(localeIdentifier: "ja_JP", phase: .downloading, fractionCompleted: -0.4)
        XCTAssertEqual(negative.fractionCompleted, 0.0)
        XCTAssertEqual(negative.formattedStatusLabel, "Downloading (0%)")
        let overOne = SpeechLocaleInstallProgress(localeIdentifier: "en_US", phase: .downloading, fractionCompleted: 1.7)
        XCTAssertEqual(overOne.fractionCompleted, 1.0)
        XCTAssertEqual(overOne.formattedStatusLabel, "Downloading (100%)")
        XCTAssertEqual(SpeechLocaleInstallProgress(localeIdentifier: "ja_JP", phase: .downloading, fractionCompleted: .nan).fractionCompleted, 0.0)
        XCTAssertEqual(
            SpeechLocaleInstallProgress(localeIdentifier: "ja_JP", phase: .downloading, completedBytes: 14_200_000, totalBytes: 48_000_000, fractionCompleted: 0.30).formattedStatusLabel,
            "Downloading (14.2 MB / 48.0 MB — 30%)"
        )
        XCTAssertEqual(SpeechLocaleInstallProgress(localeIdentifier: "en_US", phase: .downloading, fractionCompleted: 0.30).formattedStatusLabel, "Downloading (30%)")
        XCTAssertEqual(SpeechLocaleInstallProgress(localeIdentifier: "ja_JP", phase: .installed, fractionCompleted: 1.0).formattedStatusLabel, "Installed (On-Device)")
        XCTAssertEqual(SpeechLocaleInstallProgress(localeIdentifier: "ja_JP", phase: .idle).formattedStatusLabel, "Not Installed")
        XCTAssertEqual(SpeechLocaleInstallProgress(localeIdentifier: "en_US", phase: .failed, errorDescription: "Offline").formattedStatusLabel, "Install Failed (Offline)")
    }

    func testPublicCoreDTOInitializersConstructSpeechFeedSummaryAndBudgetSnapshotExternally() throws {
        let startTicks: UInt64 = 1_000
        let firstVolatileTicks = startTicks + MonotonicTime.nanosecondsToTicks(1_100_000_000)
        let feedEndTicks = startTicks + MonotonicTime.nanosecondsToTicks(1_800_000_000)
        let finalTicks = feedEndTicks + MonotonicTime.nanosecondsToTicks(120_000_000)
        let summary = SpeechFeedSummary(
            utteranceID: UUID(), localeIdentifier: "ja_JP", speechStartContinuousTicks: startTicks,
            clause1EndContinuousTicks: startTicks + MonotonicTime.nanosecondsToTicks(950_000_000),
            feedCompletedContinuousTicks: feedEndTicks, firstVolatileContinuousTicks: firstVolatileTicks,
            finalResultContinuousTicks: finalTicks, volatileEmissionCount: 5, finalTranscript: "テストメモを開いて"
        )
        XCTAssertEqual(Double(try XCTUnwrap(summary.s1FirstVolatileNanoseconds)) / 1_000_000.0, 1_100.0, accuracy: 1.0)
        XCTAssertEqual(Double(try XCTUnwrap(summary.postAudioFlushNanoseconds)) / 1_000_000.0, 120.0, accuracy: 1.0)

        let snapshot = CustomInstructionBudgetSnapshot(hardCapTokens: 200, enabledRuleCount: 2, totalRuleCount: 3, enabledTotalTokens: 42)
        XCTAssertEqual(snapshot.remainingTokens, 158)
        XCTAssertTrue(snapshot.isWithinBudget)
        XCTAssertEqual(snapshot.formattedMeterLabel, "42 / 200 tokens")

        let ttsReq = TTSUtteranceRequest(rawReplyText: "完了しました。", localeIdentifier: "ja_JP", normalizedRate: 1.8)
        XCTAssertEqual(ttsReq.normalizedRate, 1.0)
        XCTAssertEqual(TTSUtteranceRequest.maxEnglishWords, 25)
        XCTAssertEqual(TTSUtteranceRequest.maxCJKCharacters, 90)
        XCTAssertEqual(TTSUtteranceRequest.maxBargeInCutoffNanoseconds, 30_000_000)

        let appDesc = RunningApplicationDescriptor(pid: 4242, bundleIdentifier: "app.skydive.note-fixture-a", localizedName: "SkydiveNoteFixtureA")
        let target = try XCTUnwrap(SpeculativePreviewTarget(
            utteranceID: summary.utteranceID, snapshotEpoch: 2, candidateID: "#e3",
            anchorRectQuartzPt: CGRect(x: 80, y: 120, width: 120, height: 32), matchedTerm: "テストメモ", matchedAtContinuousTicks: firstVolatileTicks
        ))
        let ring = SpeculativePreviewRing(
            utteranceID: target.utteranceID, snapshotEpoch: target.snapshotEpoch, candidateID: target.candidateID, displayID: 1,
            anchorRectQuartzPt: target.anchorRectQuartzPt, highlightRectQuartzPt: target.highlightRectQuartzPt,
            badgeRectQuartzPt: CGRect(x: 80, y: 98, width: 58, height: 18), matchedTerm: target.matchedTerm, renderedAtContinuousTicks: firstVolatileTicks + 100
        )
        XCTAssertEqual(SpeculativePreviewRing.badgeLabel, "Preview")
        let phase1: SpeculativePhase1State = .previewing(target: target, renderedRing: ring, executedReversibleAction: false)
        XCTAssertEqual(Set([phase1, phase1]).count, 1)
        XCTAssertEqual(try JSONDecoder().decode(SpeculativePreviewRing.self, from: JSONEncoder().encode(ring)), ring)
        XCTAssertEqual(try JSONDecoder().decode(RunningApplicationDescriptor.self, from: JSONEncoder().encode(appDesc)), appDesc)
    }

    @MainActor
    func testExistentialDynamicDispatchForSpeechInputOutputCustomInstructionOverlayAndSessionCoordinating() async throws {
        let legacyDeniedPerm: any PermissionChecking = LegacyM1PermissionCheckerDouble(micGranted: false)
        let legacyGrantedPerm: any PermissionChecking = LegacyM1PermissionCheckerDouble(micGranted: true)
        XCTAssertEqual(legacyDeniedPerm.microphoneAuthorizationState(), .denied)
        let deniedReq = await legacyDeniedPerm.requestMicrophoneAccessIfNeeded()
        XCTAssertFalse(deniedReq)
        XCTAssertEqual(legacyGrantedPerm.microphoneAuthorizationState(), .authorized)
        let grantedReq = await legacyGrantedPerm.requestMicrophoneAccessIfNeeded()
        XCTAssertTrue(grantedReq)

        let m3PermConcrete = M3MicrophonePermissionCheckerDouble(micState: .notDetermined, grantResult: true)
        let m3Perm: any PermissionChecking = m3PermConcrete
        XCTAssertEqual(m3Perm.microphoneAuthorizationState(), .notDetermined)
        let m3Granted = await m3Perm.requestMicrophoneAccessIfNeeded()
        XCTAssertTrue(m3Granted)
        XCTAssertEqual(m3Perm.microphoneAuthorizationState(), .authorized)
        XCTAssertEqual(m3PermConcrete.requestAccessCallCount, 1)

        let legacyAssetsConcrete = LegacyM1SpeechAssetManagerDouble()
        let legacyAssets: any SpeechAssetManaging = legacyAssetsConcrete
        try await legacyAssets.requestInstallWithProgress(locale: "en_US") { _ in }
        let legacyRequested = await legacyAssetsConcrete.requestedLocales
        XCTAssertEqual(legacyRequested, ["en_US"])

        let m3Assets: any SpeechAssetManaging = M3ProgressSpeechAssetManagerDouble()
        let phaseBox = LockedPhaseBox()
        try await m3Assets.requestInstallWithProgress(locale: "ja_JP") { phaseBox.append($0.phase) }
        XCTAssertEqual(phaseBox.values(), [.downloading, .installed])

        let speechInput: any SpeechInputControlling = FakeSpeechInputControllerDouble()
        let captureMode = await speechInput.captureMode()
        XCTAssertEqual(captureMode, .pcmEvaluationOnly)
        let micChunks = await speechInput.liveMicrophoneChunkCount()
        XCTAssertEqual(micChunks, 0)
        try await speechInput.startListening(localeIdentifier: "ja_JP")
        let listening = await speechInput.isListening()
        XCTAssertTrue(listening)
        let feedSummary = try await speechInput.feedPCMChunks(PCMChunkFeedRequest(localeIdentifier: "ja_JP"))
        XCTAssertEqual(feedSummary.finalTranscript, "テストメモ")
        await speechInput.stopListening()

        let speechOutput: any SpeechOutputControlling = FakeSpeechOutputControllerDouble()
        let outcome = await speechOutput.speak(TTSUtteranceRequest(rawReplyText: "完了"), abortToken: AbortEpochSource().issueToken(isSessionActing: false))
        XCTAssertEqual(outcome, .completed(spokenText: "完了", durationNanoseconds: 240_000_000))
        let cutoffNs = await speechOutput.stopSpeakingImmediately()
        XCTAssertLessThan(cutoffNs, TTSUtteranceRequest.maxBargeInCutoffNanoseconds)
        let recordedCutoff = await speechOutput.lastCutoffLatencyNanoseconds()
        XCTAssertEqual(recordedCutoff, cutoffNs)

        let instructionStore: any CustomInstructionStoring = FakeCustomInstructionStoreDouble()
        let createdRule = try await instructionStore.createRule(scope: .allApps, appDisplayName: nil, instructionText: "Default note app is SkydiveNoteFixtureA", isEnabled: true)
        let resolvedRules = try await instructionStore.resolveActivePromptRules(frontmostBundleID: "app.skydive.note-fixture-b", targetBundleIDsInUtterance: [])
        XCTAssertEqual(resolvedRules, [createdRule])

        let appResolver: any RunningApplicationResolving = FakeRunningApplicationResolverDouble(
            apps: [RunningApplicationDescriptor(pid: 99, bundleIdentifier: "app.skydive.note-fixture-a", localizedName: "SkydiveNoteFixtureA")]
        )
        XCTAssertEqual(appResolver.runningRegularApplications().count, 1)

        let previewTarget = try XCTUnwrap(SpeculativePreviewTarget(
            utteranceID: UUID(), snapshotEpoch: 4, candidateID: "#e1", anchorRectQuartzPt: CGRect(x: 120, y: 160, width: 88, height: 28),
            matchedTerm: "テストメモ", matchedAtContinuousTicks: 700
        ))
        let legacyOverlay: any OverlayPresenting = LegacyM2OverlayPresenterDouble()
        XCTAssertNil(legacyOverlay.setSpeculativePreview(previewTarget, appearanceMode: .dark))
        XCTAssertNil(legacyOverlay.speculativePreviewRing)
        let m3Overlay: any OverlayPresenting = M3SpeculativeOverlayPresenterDouble()
        let resolvedRing = try XCTUnwrap(m3Overlay.setSpeculativePreview(previewTarget, appearanceMode: .dark))
        XCTAssertEqual(m3Overlay.speculativePreviewRing, resolvedRing)
        XCTAssertNil(m3Overlay.setSpeculativePreview(nil, appearanceMode: .dark))

        let legacySessionConcrete = LegacyM1SessionCoordinatorDouble()
        let legacySession: any SessionCoordinating = legacySessionConcrete
        XCTAssertEqual(legacySession.microphoneAuthorizationState, .authorized)
        legacySessionConcrete.permissionStatuses[.microphone] = false
        XCTAssertEqual(legacySession.microphoneAuthorizationState, .denied)
        XCTAssertNotEqual(legacySession.microphoneAuthorizationState, .notDetermined)
        let legacyMicReq = await legacySession.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(legacyMicReq)
        XCTAssertFalse(legacySession.isMicMuted)
        XCTAssertFalse(legacySession.isTTSSpeaking)
        XCTAssertNil(legacySession.lastAudioDiagnosticNotice)
        XCTAssertTrue(legacySession.speechPackInstallProgressByLocale.isEmpty)
        XCTAssertNil(legacySession.activeSpeculativePreviewRing)
        XCTAssertTrue(legacySession.customInstructionRules.isEmpty)
        XCTAssertEqual(legacySession.customInstructionBudget, .empty)
        XCTAssertNil(legacySession.customInstructionValidationMessage)
        XCTAssertEqual(legacySession.planRevision, 0)
        XCTAssertEqual(legacySession.stalePostCorrectionActionCount, 0)

        let m3SessionConcrete = M3SessionCoordinatorDouble()
        let m3Session: any SessionCoordinating = m3SessionConcrete
        XCTAssertEqual(m3Session.microphoneAuthorizationState, .notDetermined)
        let m3SessionGranted = await m3Session.requestMicrophonePermissionIfNotDetermined()
        XCTAssertTrue(m3SessionGranted)
        XCTAssertEqual(m3Session.microphoneAuthorizationState, .authorized)
        XCTAssertEqual(m3SessionConcrete.micRequestCount, 1)
        XCTAssertTrue(m3Session.isTTSSpeaking)
        XCTAssertEqual(m3Session.planRevision, 3)
        XCTAssertEqual(m3Session.stalePostCorrectionActionCount, 1)

        m3Session.createCustomInstruction(scope: .allApps, appDisplayName: nil, instructionText: "Rule 1", isEnabled: true)
        XCTAssertEqual(m3Session.customInstructionRules.count, 1)
        let ruleID = m3Session.customInstructionRules[0].id
        m3Session.setCustomInstructionEnabled(id: ruleID, isEnabled: false)
        XCTAssertEqual(m3Session.customInstructionBudget.enabledTotalTokens, 0)
        m3Session.deleteCustomInstruction(id: ruleID)
        XCTAssertTrue(m3Session.customInstructionRules.isEmpty)
        m3Session.dismissCustomInstructionValidationMessage()
        XCTAssertNil(m3Session.customInstructionValidationMessage)

        await m3Session.activateVoiceListeningForEvaluation()
        XCTAssertEqual(m3Session.inputModality, .voice)
        XCTAssertEqual(m3Session.sessionState, .listening)
        await m3Session.activateTextModeForEvaluation()
        XCTAssertEqual(m3Session.inputModality, .text)
        await m3Session.setSpeechAssetManagerOverrideForTesting(m3Assets)
        await m3Session.flushPendingCoordinatorCommands()
        XCTAssertEqual(m3SessionConcrete.voiceEvalActivationCount, 1)
        XCTAssertEqual(m3SessionConcrete.textEvalActivationCount, 1)
        XCTAssertEqual(m3SessionConcrete.overrideInstallCount, 1)
        XCTAssertEqual(m3SessionConcrete.flushCount, 1)
    }

    func testSpeechInputControllingExplicitVsAnonymousSessionContractAndUInt64MaxNoOverflow() async throws {
        // Explicit monotonicity, return Bool, ID-0 not poisoning explicit IDs, and ifMatchingSessionID ignoring ID-0.
        do {
            let speechInput: any SpeechInputControlling = FakeSpeechInputControllerDouble()
            let started1 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            XCTAssertTrue(started1)
            let isListening1 = await speechInput.isListening()
            XCTAssertTrue(isListening1)

            // Reject duplicate/older explicit IDs without disturbing active session 1.
            let startedDup = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            XCTAssertFalse(startedDup)
            let stillListening1 = await speechInput.isListening()
            XCTAssertTrue(stillListening1)

            await speechInput.stopListening(cancellingSessionIDsUpTo: 2)
            let listeningAfterCancel2 = await speechInput.isListening()
            XCTAssertFalse(listeningAfterCancel2)

            // Anonymous ID-0 session does not advance explicit accepted/watermark counters.
            let startedZero = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 0)
            XCTAssertTrue(startedZero)
            await speechInput.stopListening(cancellingSessionIDsUpTo: 2)
            let stillListeningAfterDup2 = await speechInput.isListening()
            XCTAssertTrue(stillListeningAfterDup2)
            await speechInput.stopListening(ifMatchingSessionID: 1)
            let stillListeningAfterIfMatch1 = await speechInput.isListening()
            XCTAssertTrue(stillListeningAfterIfMatch1)
            await speechInput.stopListening()

            // Explicit ID 3 is still accepted after ID-0 started/stopped.
            let started3 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 3)
            XCTAssertTrue(started3)
            await speechInput.stopListening()
        }

        // UInt64.max watermark does not overflow when starting ID-0 and preserves duplicate watermark protection.
        do {
            let speechInput: any SpeechInputControlling = FakeSpeechInputControllerDouble()
            await speechInput.stopListening(cancellingSessionIDsUpTo: UInt64.max)
            let startedZero = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 0)
            XCTAssertTrue(startedZero)
            let listeningZero = await speechInput.isListening()
            XCTAssertTrue(listeningZero)

            await speechInput.stopListening(cancellingSessionIDsUpTo: UInt64.max)
            let stillListeningAfterMax = await speechInput.isListening()
            XCTAssertTrue(stillListeningAfterMax)

            let startedMax = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: UInt64.max)
            XCTAssertFalse(startedMax)
            let stillListeningAfterRejectedMax = await speechInput.isListening()
            XCTAssertTrue(stillListeningAfterRejectedMax)

            await speechInput.stopListening()
            let stopped = await speechInput.isListening()
            XCTAssertFalse(stopped)
        }

        // Explicit 1 -> stopListening() -> ID-0 -> cancellingSessionIDsUpTo(2) stops ID-0.
        do {
            let speechInput: any SpeechInputControlling = FakeSpeechInputControllerDouble()
            let started1 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            XCTAssertTrue(started1)
            await speechInput.stopListening()
            let startedZero = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 0)
            XCTAssertTrue(startedZero)
            await speechInput.stopListening(cancellingSessionIDsUpTo: 2)
            let listeningAfterCancel2 = await speechInput.isListening()
            XCTAssertFalse(listeningAfterCancel2)
        }

        // Default startListening(localeIdentifier:) delegates to listeningSessionID == 0, stamps Optional(0),
        // and does NOT poison explicit ID 1 (which stamps Optional(1)).
        do {
            let speechInput: any SpeechInputControlling = FakeSpeechInputControllerDouble()
            var eventIterator = speechInput.events.makeAsyncIterator()

            try await speechInput.startListening(localeIdentifier: "ja_JP")
            _ = try await speechInput.feedPCMChunks(PCMChunkFeedRequest(localeIdentifier: "ja_JP"))
            guard let anonEvent = await eventIterator.next(),
                  case .speechStarted(_, _, _, let anonSessionID) = anonEvent else {
                return XCTFail("Expected .speechStarted event from anonymous default startListening")
            }
            XCTAssertEqual(anonSessionID, 0)
            await speechInput.stopListening()

            let started1 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            XCTAssertTrue(started1)
            _ = try await speechInput.feedPCMChunks(PCMChunkFeedRequest(localeIdentifier: "ja_JP"))
            guard let explicitEvent = await eventIterator.next(),
                  case .speechStarted(_, _, _, let explicitSessionID) = explicitEvent else {
                return XCTFail("Expected .speechStarted event from explicit session ID 1")
            }
            XCTAssertEqual(explicitSessionID, 1)
            await speechInput.stopListening()
        }

        // Synchronous invalidation advances the watermark without blocking/hopping onto the actor.
        do {
            let speechInput: any SpeechInputControlling = FakeSpeechInputControllerDouble()
            speechInput.invalidateListeningSessionsSynchronously(upTo: 5)
            let rejected5 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 5)
            XCTAssertFalse(rejected5)
            let rejected4 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 4)
            XCTAssertFalse(rejected4)
            let accepted6 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 6)
            XCTAssertTrue(accepted6)
            let listening6 = await speechInput.isListening()
            XCTAssertTrue(listening6)

            speechInput.invalidateListeningSessionsSynchronously(upTo: 3)
            let stillListening6 = await speechInput.isListening()
            XCTAssertTrue(stillListening6)

            speechInput.invalidateListeningSessionsSynchronously(upTo: UInt64.max)
            let rejectedMax = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: UInt64.max)
            XCTAssertFalse(rejectedMax)
            let startedAnon = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 0)
            XCTAssertTrue(startedAnon)
            await speechInput.stopListening()
        }
    }

    func testR29A3FakeSpeechInputControllerDoubleAnonymousFloorParity() async throws {
        let speechInput: any SpeechInputControlling = FakeSpeechInputControllerDouble()
        await speechInput.stopListening(ifMatchingSessionID: 5)
        let startedAnon = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 0)
        XCTAssertTrue(startedAnon)
        let listeningAnon = await speechInput.isListening()
        XCTAssertTrue(listeningAnon)

        let rejected5 = try await speechInput.startListening(localeIdentifier: "ja_JP", listeningSessionID: 5)
        XCTAssertFalse(rejected5)
        let stillListening = await speechInput.isListening()
        XCTAssertTrue(stillListening)

        await speechInput.stopListening(cancellingSessionIDsUpTo: 1)
        let listeningAfterCancel1 = await speechInput.isListening()
        XCTAssertFalse(listeningAfterCancel1)
    }
}
