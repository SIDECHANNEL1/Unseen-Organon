import AppKit
import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveOrchestrator
import SkydiveUI
import SwiftUI
import XCTest
import os

// MARK: - Deterministic Seams Driving Live SessionCoordinator -> SessionUIStore -> SkydiveUI

private struct PermissionStateBox: Sendable {
    var permissions: [PermissionKind: Bool]
    var hasMicHardware: Bool
    var openedTargets: [SettingsNavigationTarget] = []
}

private final class ConfigurablePermissionChecker: PermissionChecking, Sendable {
    private let lock: OSAllocatedUnfairLock<PermissionStateBox>

    init(
        permissions: [PermissionKind: Bool] = [
            .screenRecording: true,
            .accessibility: true,
            .inputMonitoring: true,
            .microphone: true
        ],
        hasMicHardware: Bool = true
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: PermissionStateBox(
                permissions: permissions,
                hasMicHardware: hasMicHardware
            )
        )
    }

    func setGranted(_ granted: Bool, for kind: PermissionKind) {
        lock.withLock { $0.permissions[kind] = granted }
    }

    func isGranted(_ kind: PermissionKind) -> Bool {
        lock.withLock { $0.permissions[kind] ?? false }
    }

    func hasAudioInputDevice() -> Bool {
        lock.withLock { $0.hasMicHardware }
    }

    func openSystemSettings(for target: SettingsNavigationTarget) {
        lock.withLock { $0.openedTargets.append(target) }
    }
}

private actor ConfigurableSpeechAssetManager: SpeechAssetManaging {
    private var supported: Set<String>
    private var installed: Set<String>
    private var shouldThrowOnInstall: Bool

    init(
        supported: Set<String> = ["ja_JP", "en_US"],
        installed: Set<String> = ["ja_JP", "en_US"],
        shouldThrowOnInstall: Bool = true
    ) {
        self.supported = supported
        self.installed = installed
        self.shouldThrowOnInstall = shouldThrowOnInstall
    }

    func setInstalled(_ locales: Set<String>) {
        self.installed = locales
    }

    func supportedLocales() async -> Set<String> {
        supported
    }

    func installedLocales() async -> Set<String> {
        installed
    }

    func requestInstall(locale: String) async throws {
        if shouldThrowOnInstall {
            struct UnavailableInM1Error: Error {}
            throw UnavailableInM1Error()
        }
        installed.insert(locale)
    }
}

private actor SmokePerceptionCapturer: PerceptionCapturing {
    private var candidates: [CandidateElement]

    init(candidates: [CandidateElement]) {
        self.candidates = candidates
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        let stamped = candidates.map { item -> CandidateElement in
            var copy = item
            copy.snapshotEpoch = epoch
            return copy
        }
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: 4242,
            frontmostBundleID: "app.skydive.fixture",
            frontmostAppName: "SkydiveFixture",
            windowID: 12,
            windowTitle: "Smoke Window",
            isPartialSnapshot: false,
            candidates: stamped
        )
    }
}

private struct SmokeBackendState: Sendable {
    var readiness: BackendReadiness
    var scriptedDecision: StepDecision?
    var streamError: ProviderError?
    var suspendDuringDecide: Bool = false
    var activeContinuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation?
    var decideStartedWaiters: [CheckedContinuation<Void, Never>] = []
}

private final class SmokeModelBackend: ModelBackend, Sendable {
    let id: BackendID
    let latencyClass: BackendLatencyClass
    private let badge: ProvenanceBadge
    private let lock: OSAllocatedUnfairLock<SmokeBackendState>

    init(
        id: BackendID = .appleFoundationModels,
        latencyClass: BackendLatencyClass = .classBLocalOrFM,
        readiness: BackendReadiness = .ready,
        badge: ProvenanceBadge = .appleFoundationModelsDefault,
        scriptedDecision: StepDecision? = StepDecision(mode: .done, replyText: "完了しました。"),
        streamError: ProviderError? = nil,
        suspendDuringDecide: Bool = false
    ) {
        self.id = id
        self.latencyClass = latencyClass
        self.badge = badge
        self.lock = OSAllocatedUnfairLock(
            initialState: SmokeBackendState(
                readiness: readiness,
                scriptedDecision: scriptedDecision,
                streamError: streamError,
                suspendDuringDecide: suspendDuringDecide
            )
        )
    }

    func configure(
        readiness: BackendReadiness = .ready,
        scriptedDecision: StepDecision? = StepDecision(mode: .done, replyText: "完了しました。"),
        streamError: ProviderError? = nil,
        suspendDuringDecide: Bool = false
    ) {
        lock.withLock { state in
            state.readiness = readiness
            state.scriptedDecision = scriptedDecision
            state.streamError = streamError
            state.suspendDuringDecide = suspendDuringDecide
        }
    }

    func waitForDecideStart() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyActive = lock.withLock { state -> Bool in
                if state.activeContinuation != nil {
                    return true
                }
                state.decideStartedWaiters.append(cont)
                return false
            }
            if alreadyActive {
                cont.resume()
            }
        }
    }

    func finishSuspendedDecide(with decision: StepDecision? = nil) {
        let cont = lock.withLock { state -> AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation? in
            let current = state.activeContinuation
            state.activeContinuation = nil
            return current
        }
        if let decision {
            cont?.yield(.completed(decision, promptTokens: 96))
        }
        cont?.finish()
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
            allowsConcurrentTurns: (id != .appleFoundationModels)
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        badge
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        112
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        let snapshot = lock.withLock { $0 }
        if snapshot.suspendDuringDecide {
            return AsyncThrowingStream { continuation in
                let waiters = self.lock.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.activeContinuation = continuation
                    let drained = state.decideStartedWaiters
                    state.decideStartedWaiters.removeAll()
                    return drained
                }
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }

        return AsyncThrowingStream { continuation in
            if let err = snapshot.streamError {
                continuation.finish(throwing: err)
                return
            }
            if let decision = snapshot.scriptedDecision {
                continuation.yield(.completed(decision, promptTokens: 112))
            }
            continuation.finish()
        }
    }

    func cancelActiveTurn() async {
        finishSuspendedDecide(with: nil)
    }
}

private actor SuspendingMotorExecutor: MotorExecuting {
    private var suspendOnExecute: Bool = false
    private var isAwaitingRelease: Bool = false
    private var executeStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func setSuspendOnExecute(_ suspend: Bool) {
        self.suspendOnExecute = suspend
    }

    func waitForExecuteStart() async {
        if isAwaitingRelease {
            return
        }
        await withCheckedContinuation { cont in
            executeStartedWaiters.append(cont)
        }
    }

    func releaseSuspendedExecute() {
        isAwaitingRelease = false
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        if suspendOnExecute {
            isAwaitingRelease = true
            let startWaiters = executeStartedWaiters
            executeStartedWaiters.removeAll()
            for waiter in startWaiters {
                waiter.resume()
            }
            if isAwaitingRelease {
                await withCheckedContinuation { cont in
                    releaseWaiters.append(cont)
                }
            }
        }
        if abortToken.isAborted {
            return .aborted(nil)
        }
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

// MARK: - SessionStateMatrixSmokeTests (WS-11 / Gate G3-Merge & Gate G1b)

final class SessionStateMatrixSmokeTests: XCTestCase {
    private struct ExpectedMatrixRow {
        let state: SessionState
        let modality: InputModality
        let expectedPill: String
        let expectedBannerTitle: String?
        let expectedControls: [String]
    }

    @MainActor
    func testLiveSeamDrivenM1ReachableRowsRenderExactSection6_2PillsBannersAndControls() async throws {
        // Default first-launch SessionCoordinator + SessionUIStore (`modelNotReady`, zero silent fallback).
        let defaultCoordinator = SessionCoordinator()
        let defaultStore = SessionUIStore(coordinator: defaultCoordinator)
        await defaultStore.syncFromCoordinator()

        // Row 1: `.idle`
        assertHUDAndCorePresentation(
            on: defaultStore,
            expected: ExpectedMatrixRow(
                state: .idle,
                modality: .text,
                expectedPill: "Idle",
                expectedBannerTitle: nil,
                expectedControls: ["Composer", "Voice Mode (⌘D)", "Model"]
            )
        )

        // Row 10: `.paused(.modelUnavailable(.modelNotReady))` on default Apple FM startup probe — ZERO silent fallback.
        await defaultCoordinator.handleInlineControl(.recheckReadiness)
        await defaultStore.syncFromCoordinator()
        XCTAssertEqual(defaultStore.savedModelSelection, .appleFoundationModels)
        XCTAssertEqual(defaultStore.provenanceBadge.brainLabel, "Apple FM -> This Mac")
        XCTAssertEqual(defaultStore.provenanceBadge.formattedSentSummary, "0 bytes external")
        assertHUDAndCorePresentation(
            on: defaultStore,
            expected: ExpectedMatrixRow(
                state: .paused(.modelUnavailable(.modelNotReady)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Apple Foundation Model Not Ready (modelNotReady)",
                expectedControls: ["Re-check Readiness", "Select Model…"]
            )
        )

        // Configure controllable harness for the remaining M1-reachable rows.
        let candidate = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 4242,
            bundleID: "app.skydive.fixture",
            windowID: 12,
            role: "AXButton",
            title: "Step 1",
            screenRectPt: CGRect(x: 100, y: 120, width: 80, height: 28)
        )
        let perception = SmokePerceptionCapturer(candidates: [candidate])
        let permissions = ConfigurablePermissionChecker()
        let speechAssets = ConfigurableSpeechAssetManager()
        let abortController = LocalAbortEpochController()
        let motor = SuspendingMotorExecutor()
        let backend = SmokeModelBackend()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            abortController: abortController,
            permissionChecker: permissions,
            speechAssets: speechAssets,
            selectedSpeechLocale: "ja_JP"
        )
        let store = SessionUIStore(coordinator: coordinator)
        await store.syncFromCoordinator()

        // Row 2: `.listening` (Voice Mode with mic granted & `ja_JP` installed)
        await coordinator.toggleInputModality()
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .listening,
                modality: .voice,
                expectedPill: "Listening",
                expectedBannerTitle: nil,
                expectedControls: ["Composer", "Mute Mic", "Text Mode (⌘D)", "Model"]
            )
        )

        // Row 3: `.muted` (separate Mute Mic button while staying in Voice Mode)
        await coordinator.setMicMuted(true)
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .muted,
                modality: .voice,
                expectedPill: "Muted",
                expectedBannerTitle: nil,
                expectedControls: ["Composer", "Unmute Mic", "Text Mode (⌘D)", "Model"]
            )
        )

        // Return to `.idle` in Text Mode for deterministic turn tests.
        await coordinator.switchToTextModality()
        await store.syncFromCoordinator()
        XCTAssertEqual(store.sessionState, .idle)

        // Row 4: `.thinking` (while `ModelBackend.decide` stream is suspended in-flight)
        backend.configure(readiness: .ready, suspendDuringDecide: true)
        let thinkingTask = Task {
            await coordinator.submitUserText("Step 1 を確認")
        }
        await backend.waitForDecideStart()
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .thinking,
                modality: .text,
                expectedPill: "Thinking",
                expectedBannerTitle: nil,
                expectedControls: ["Stop"]
            )
        )
        backend.finishSuspendedDecide(with: StepDecision(mode: .done, replyText: "確認しました。"))
        await thinkingTask.value
        await store.syncFromCoordinator()
        XCTAssertEqual(store.sessionState, .idle)

        // Row 5: `.acting` + Row 7: `.paused(.manualTakeover)`
        let clickStep = StepDecision(
            mode: .act,
            replyText: "Step 1 をクリックします。",
            action: ActionSpec(
                target: .candidateID("#e1"),
                kind: .click,
                parameters: ActionParameters()
            )
        )
        await motor.setSuspendOnExecute(true)
        backend.configure(readiness: .ready, scriptedDecision: clickStep, suspendDuringDecide: false)
        let actingTask = Task {
            await coordinator.submitUserText("Step 1 をクリック")
        }
        await motor.waitForExecuteStart()
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .acting,
                modality: .text,
                expectedPill: "Acting",
                expectedBannerTitle: nil,
                expectedControls: ["Stop"]
            )
        )

        _ = abortController.emitAbort(branch: .nonSkydiveTakeover)
        await motor.releaseSuspendedExecute()
        await actingTask.value
        await motor.setSuspendOnExecute(false)
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.manualTakeover),
                modality: .text,
                expectedPill: "Paused: Takeover",
                expectedBannerTitle: "Manual input detected — task paused.",
                expectedControls: ["Resume", "Stop"]
            )
        )

        // Row 8: `.paused(.modelChanged)` (mid-task / paused backend switch updates Provenance BEFORE next turn)
        let switchedEndpointID = UUID()
        let switchedBackend = SmokeModelBackend(
            id: .openAICompatible(endpointID: switchedEndpointID),
            latencyClass: .classADirectAPI,
            readiness: .ready,
            badge: ProvenanceBadge(
                brainLabel: "OpenAI-Compatible -> api.example.test:443",
                payerLabel: "User API Key",
                transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                transmitsExternally: true,
                activeCustomRuleCount: 0
            )
        )
        await coordinator.setModelBackend(switchedBackend)
        await store.syncFromCoordinator()
        XCTAssertEqual(store.provenanceBadge.brainLabel, "OpenAI-Compatible -> api.example.test:443")
        XCTAssertEqual(store.provenanceBadge.formattedSentSummary, "Text + AX/OCR")
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.modelChanged),
                modality: .text,
                expectedPill: "Paused: Model Changed",
                expectedBannerTitle: "Model changed — review destination, then resume.",
                expectedControls: ["Resume", "Stop"]
            )
        )

        // Switch back to controllable backend for unavailability/error matrix.
        await coordinator.setModelBackend(backend)

        // Row 11: `.paused(.modelUnavailable(.appleIntelligenceNotEnabled))`
        backend.configure(readiness: .unavailable(.appleIntelligenceNotEnabled))
        await coordinator.handleInlineControl(.recheckReadiness)
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.modelUnavailable(.appleIntelligenceNotEnabled)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Apple Intelligence Disabled (appleIntelligenceNotEnabled)",
                expectedControls: ["Open System Settings", "Select Model…"]
            )
        )

        // Row 12: `.paused(.modelUnavailable(.deviceNotEligible))`
        backend.configure(readiness: .unavailable(.deviceNotEligible))
        await coordinator.handleInlineControl(.recheckReadiness)
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.modelUnavailable(.deviceNotEligible)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Mac Not Eligible for On-Device Model (deviceNotEligible)",
                expectedControls: ["Select Model…"]
            )
        )

        // Row 13: `.paused(.modelUnavailable(.runtimeMissingOrInvalid))`
        backend.configure(readiness: .unavailable(.runtimeMissingOrInvalid))
        await coordinator.handleInlineControl(.recheckReadiness)
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.modelUnavailable(.runtimeMissingOrInvalid)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Selected Runtime Unavailable, Unsigned, or Uncontainable",
                expectedControls: ["Re-check Readiness", "Select Model…"]
            )
        )

        // Row 14: `.paused(.authRequired)`
        backend.configure(readiness: .ready, scriptedDecision: nil, streamError: .authRequired)
        await coordinator.submitUserText("Auth test")
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.authRequired),
                modality: .text,
                expectedPill: "Paused: Sign-In Required",
                expectedBannerTitle: "Authentication Required or Expired",
                expectedControls: ["Sign In / Update Key…", "Select Model…"]
            )
        )

        // Row 15: `.paused(.quotaOrRateLimited)` (verifying it exits `.listening` and pauses both mic & task)
        await coordinator.toggleInputModality()
        await store.syncFromCoordinator()
        XCTAssertEqual(store.sessionState, .listening)
        await coordinator.handleQuotaOrRateLimited(retryAfterSeconds: 30)
        await store.syncFromCoordinator()
        XCTAssertEqual(store.lastQuotaOrLimitNotice, "Rate or plan quota limit reached (retry after 30s).")
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.quotaOrRateLimited),
                modality: .voice,
                expectedPill: "Paused: Limit Reached",
                expectedBannerTitle: "Rate or Plan Quota Limit Reached (Mic & Task Paused)",
                expectedControls: ["Resume", "Resume Task Only (Muted)", "Select Model…"]
            )
        )
        await coordinator.switchToTextModality()

        // Row 17: `.paused(.permissionRevoked(.accessibility))`
        permissions.setGranted(false, for: .accessibility)
        backend.configure(readiness: .ready, scriptedDecision: StepDecision(mode: .done, replyText: "OK"))
        await coordinator.submitUserText("Check AX revocation")
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.permissionRevoked(.accessibility)),
                modality: .text,
                expectedPill: "Paused: Permission Needed",
                expectedBannerTitle: "Accessibility Access Required",
                expectedControls: ["Open Privacy Settings", "Resume"]
            )
        )
        permissions.setGranted(true, for: .accessibility)

        // Row 18: `.paused(.networkError)` (no silent fallback performed)
        backend.configure(
            readiness: .ready,
            scriptedDecision: nil,
            streamError: .crossOriginRedirectRefused(
                fromOrigin: "http://127.0.0.1:11434",
                toOrigin: "https://redirect.example.test:443",
                statusCode: 303
            )
        )
        await coordinator.submitUserText("Network redirect test")
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.networkError),
                modality: .text,
                expectedPill: "Paused: Network Error",
                expectedBannerTitle: "Connection Failed (No Fallback Performed)",
                expectedControls: ["Resume", "Select Model…"]
            )
        )

        // Row 19: `.paused(.speechAssetMissing(localeIdentifier: "ja_JP"))`
        await speechAssets.setInstalled([])
        await coordinator.requestSpeechPackInstall(locale: "ja_JP")
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.speechAssetMissing(localeIdentifier: "ja_JP")),
                modality: .text,
                expectedPill: "Paused: Speech Pack Needed",
                expectedBannerTitle: "On-Device Speech Pack Required (ja_JP)",
                expectedControls: ["Install Speech Pack", "Switch to Text (⌘D)"]
            )
        )
        await speechAssets.setInstalled(["ja_JP", "en_US"])

        // Row 20: `.paused(.targetAmbiguousOrStalled)` (missing candidate ID `#e999`)
        let missingTargetDecision = StepDecision(
            mode: .act,
            replyText: "探しています。",
            action: ActionSpec(
                target: .candidateID("#e999"),
                kind: .click,
                parameters: ActionParameters()
            )
        )
        backend.configure(readiness: .ready, scriptedDecision: missingTargetDecision, streamError: nil)
        await coordinator.submitUserText("Missing target test")
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .paused(.targetAmbiguousOrStalled),
                modality: .text,
                expectedPill: "Paused: Needs Guidance",
                expectedBannerTitle: "Target Ambiguous or Unchanged After Retry",
                expectedControls: ["Resume", "Select Model…", "Stop"]
            )
        )

        // Row 21: `.stopped`
        await coordinator.stopSession()
        await store.syncFromCoordinator()
        assertHUDAndCorePresentation(
            on: store,
            expected: ExpectedMatrixRow(
                state: .stopped,
                modality: .text,
                expectedPill: "Stopped",
                expectedBannerTitle: nil,
                expectedControls: ["Composer", "Voice Mode (⌘D)", "Model"]
            )
        )
    }

    @MainActor
    func testStateInjectedRenderMatrixForAll19NonM5RowsAllPermissionKindsAndKeychain34018SettingsNotice() {
        let store = SessionUIStore()

        // State-injected render verification for `.visionUnsupported` (Row 9), `.runtimeMissingOrInvalid` (Row 13),
        // Voice-modality variants of `.idle` / `.thinking` / `.acting` / `.stopped`, and all 4 `PermissionKind` variants of Row 17.
        let injectedRows: [ExpectedMatrixRow] = [
            ExpectedMatrixRow(
                state: .idle,
                modality: .voice,
                expectedPill: "Idle",
                expectedBannerTitle: nil,
                expectedControls: ["Composer", "Text Mode (⌘D)", "Model"]
            ),
            ExpectedMatrixRow(
                state: .thinking,
                modality: .voice,
                expectedPill: "Thinking",
                expectedBannerTitle: nil,
                expectedControls: ["Stop", "Mute Mic"]
            ),
            ExpectedMatrixRow(
                state: .acting,
                modality: .voice,
                expectedPill: "Acting",
                expectedBannerTitle: nil,
                expectedControls: ["Stop", "Mute Mic"]
            ),
            ExpectedMatrixRow(
                state: .stopped,
                modality: .voice,
                expectedPill: "Stopped",
                expectedBannerTitle: nil,
                expectedControls: ["Composer", "Unmute Mic", "Model"]
            ),
            ExpectedMatrixRow(
                state: .paused(.visionUnsupported),
                modality: .text,
                expectedPill: "Paused: Vision Unsupported",
                expectedBannerTitle: "Selected Model Has No Image Input (Visual Step Blocked)",
                expectedControls: ["Select Model…", "Stop"]
            ),
            ExpectedMatrixRow(
                state: .paused(.modelUnavailable(.runtimeMissingOrInvalid)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Selected Runtime Unavailable, Unsigned, or Uncontainable",
                expectedControls: ["Re-check Readiness", "Select Model…"]
            ),
            ExpectedMatrixRow(
                state: .paused(.permissionRevoked(.screenRecording)),
                modality: .text,
                expectedPill: "Paused: Permission Needed",
                expectedBannerTitle: "Screen Recording Access Required",
                expectedControls: ["Open Privacy Settings", "Resume"]
            ),
            ExpectedMatrixRow(
                state: .paused(.permissionRevoked(.accessibility)),
                modality: .text,
                expectedPill: "Paused: Permission Needed",
                expectedBannerTitle: "Accessibility Access Required",
                expectedControls: ["Open Privacy Settings", "Resume"]
            ),
            ExpectedMatrixRow(
                state: .paused(.permissionRevoked(.inputMonitoring)),
                modality: .text,
                expectedPill: "Paused: Permission Needed",
                expectedBannerTitle: "Input Monitoring Access Required",
                expectedControls: ["Open Privacy Settings", "Resume"]
            ),
            ExpectedMatrixRow(
                state: .paused(.permissionRevoked(.microphone)),
                modality: .voice,
                expectedPill: "Paused: Permission Needed",
                expectedBannerTitle: "Microphone Access Required",
                expectedControls: ["Open Privacy Settings", "Resume"]
            )
        ]

        for row in injectedRows {
            store.sessionState = row.state
            store.inputModality = row.modality
            assertHUDAndCorePresentation(on: store, expected: row)
        }

        // Verify `Apple Foundation Model Not Ready (modelNotReady)` `[ Select Model… ]` opens Settings Tab 2
        // non-modally and surfaces the honest `-34018` session-memory Keychain disclosure.
        store.sessionState = .paused(.modelUnavailable(.modelNotReady))
        store.inputModality = .text
        store.keychainPersistenceMode = .sessionEphemeralFallback(
            reason: "errSecMissingEntitlement (-34018)"
        )

        let settingsController = SkydiveSettingsWindowController(
            coordinator: store,
            initialTab: .permissionsAndReadiness,
            contentRect: NSRect(x: 140, y: 140, width: 780, height: 620)
        )
        defer { settingsController.closeSettings() }

        store.handleInlineControl(.selectModel)
        XCTAssertTrue(settingsController.settingsWindow.isVisible)
        XCTAssertEqual(settingsController.selectedTab, .modelsAndAccounts)
        XCTAssertNil(NSApp?.modalWindow)

        settingsController.settingsWindow.contentView?.layoutSubtreeIfNeeded()
        let tab2Descriptor = ModelsAccountsSettingsTabDescriptor.resolve(from: store)
        XCTAssertEqual(
            tab2Descriptor.modelPicker.appleFMRow.unavailableBannerTitle,
            "Apple Foundation Model Not Ready (modelNotReady)"
        )
        XCTAssertTrue(tab2Descriptor.keychainDisclosure.isEphemeralFallbackActive)
        XCTAssertEqual(tab2Descriptor.keychainDisclosure.badgeLabel, "Session-Memory Only (-34018)")
        XCTAssertTrue(tab2Descriptor.keychainDisclosure.disclosureText.contains("errSecMissingEntitlement (-34018)"))
        XCTAssertTrue(tab2Descriptor.keychainDisclosure.disclosureText.contains("live Data Protection Keychain persistence is unavailable"))
        XCTAssertTrue(tab2Descriptor.keychainDisclosure.disclosureText.contains("never written to disk"))
    }

    // MARK: - Assertion Helper Mounting Live SkydiveHUDView Inside NSHostingView

    @MainActor
    private func assertHUDAndCorePresentation(
        on store: SessionUIStore,
        expected: ExpectedMatrixRow,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(store.sessionState, expected.state, file: file, line: line)
        XCTAssertEqual(store.inputModality, expected.modality, file: file, line: line)

        let presentation = store.statePresentation
        XCTAssertEqual(presentation.hudPill, expected.expectedPill, file: file, line: line)
        XCTAssertEqual(presentation.inlineBannerTitle, expected.expectedBannerTitle, file: file, line: line)
        XCTAssertEqual(presentation.controlLabels, expected.expectedControls, file: file, line: line)

        let hudLayout = SkydiveHUDLayoutDescriptor.resolve(from: store)
        XCTAssertEqual(hudLayout.hudPillLabel, expected.expectedPill, file: file, line: line)
        XCTAssertEqual(hudLayout.bannerDescriptor?.title, expected.expectedBannerTitle, file: file, line: line)

        if let expectedBanner = expected.expectedBannerTitle {
            XCTAssertEqual(hudLayout.bannerDescriptor?.title, expectedBanner, file: file, line: line)
            XCTAssertEqual(hudLayout.bannerDescriptor?.controlLabels, expected.expectedControls, file: file, line: line)
        } else {
            XCTAssertNil(hudLayout.bannerDescriptor, file: file, line: line)
        }

        // Mount real `SkydiveHUDView` in `NSHostingView` and force AppKit layout pass to verify zero runtime view errors.
        let hostingView = NSHostingView(rootView: SkydiveHUDView(coordinator: store))
        hostingView.frame = NSRect(x: 0, y: 0, width: 780, height: 220)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hostingView.fittingSize.width, 0, file: file, line: line)
        XCTAssertGreaterThan(hostingView.fittingSize.height, 0, file: file, line: line)
    }
}
