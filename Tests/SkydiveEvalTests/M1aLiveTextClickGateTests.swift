import AppKit
import CoreGraphics
import Darwin
import Foundation
import SkydiveAudio
import SkydiveCore
import SkydiveEval
import SkydiveMotor
import SkydiveOrchestrator
import SkydivePerception
import SkydiveProviders
import XCTest
import os

// MARK: - Offline Test Doubles

private struct UnavailableModelNotReadyProvider: AvailabilityProviding {
    func currentAppleFMAvailability() -> Result<Int?, ModelUnavailableReason> {
        .failure(.modelNotReady)
    }
}

private struct AllGrantedOfflinePermissionChecker: PermissionChecking {
    func isGranted(_ kind: PermissionKind) -> Bool {
        true
    }

    func hasAudioInputDevice() -> Bool {
        true
    }

    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

private actor OfflineFixturePerceptionStub: PerceptionCapturing {
    private static let fixturePID: Int32 = 8_100
    private static let fixtureBundleID: String = "app.skydive.grid-fixture"
    private static let fixtureAppName: String = "SkydiveGridFixture"
    private static let fixtureWindowID: UInt32 = 501
    private static let buttonRole: String = "AXButton"

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        var buttons: [CandidateElement] = []
        buttons.reserveCapacity(6)

        for idx in 1...6 {
            let zeroBased: Int = idx - 1
            let column: Int = zeroBased % 3
            let row: Int = zeroBased / 3
            let originX: CGFloat = CGFloat(120 + (column * 168))
            let originY: CGFloat = CGFloat(380 + (row * 60))
            let buttonRect = CGRect(x: originX, y: originY, width: 156, height: 48)
            let candidateID: String = "#e\(idx)"
            let buttonTitle: String = "Step \(idx)"

            let element = CandidateElement(
                id: candidateID,
                snapshotEpoch: epoch,
                pid: Self.fixturePID,
                bundleID: Self.fixtureBundleID,
                windowID: Self.fixtureWindowID,
                role: Self.buttonRole,
                title: buttonTitle,
                enabled: true,
                focused: false,
                screenRectPt: buttonRect
            )
            buttons.append(element)
        }

        let capturedTicks: UInt64 = MonotonicTime.nowTicks()
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: capturedTicks,
            frontmostPID: Self.fixturePID,
            frontmostBundleID: Self.fixtureBundleID,
            frontmostAppName: Self.fixtureAppName,
            windowID: Self.fixtureWindowID,
            windowTitle: Self.fixtureAppName,
            isPartialSnapshot: false,
            candidates: buttons,
            roiCrop: nil
        )
    }
}

private actor OfflineClickRecordingMotorStub: MotorExecuting {
    private(set) var clickedCandidateIDs: [String] = []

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
        if action.kind == .click, let candidate {
            clickedCandidateIDs.append(candidate.id)
        }
        let ticks: UInt64 = MonotonicTime.nowTicks()
        let record = MotorDispatchRecord(
            stepIndex: stepIndex,
            kind: .axPerformPress,
            emittedAtContinuousTicks: ticks
        )
        return .executed(record)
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

private final class DeterministicOpenAISSETransport: HTTPTransport, Sendable {
    private let capturedAuthHeaders = OSAllocatedUnfairLock<[String]>(initialState: [])
    private let ssePayload: Data

    init(decisionJSON: String) {
        let escapedContent: String
        if let encoded = try? JSONEncoder().encode(decisionJSON),
           let literal = String(data: encoded, encoding: .utf8) {
            escapedContent = literal
        } else {
            escapedContent = "\"{}\""
        }

        let firstChunkLine: String =
            "data: {\"id\":\"chatcmpl-ws7\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\(escapedContent)}}],\"usage\":{\"prompt_tokens\":312}}"
        let streamLines: [String] = [
            firstChunkLine,
            "",
            "data: [DONE]",
            ""
        ]
        let joinedText: String = streamLines.joined(separator: "\n")
        self.ssePayload = Data(joinedText.utf8)
    }

    var observedAuthHeaders: [String] {
        capturedAuthHeaders.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        recordAuth(from: request)
        let responseHeaders: [String: String] = ["Content-Type": "text/event-stream"]
        return HTTPResponseData(
            statusCode: 200,
            headers: responseHeaders,
            body: ssePayload,
            url: request.url
        )
    }

    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        recordAuth(from: request)
        let payload: Data = ssePayload
        let responseHeaders: [String: String] = ["Content-Type": "text/event-stream"]
        let chunkStream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(payload)
            continuation.finish()
        }
        return HTTPByteStreamResponse(
            statusCode: 200,
            headers: responseHeaders,
            url: request.url,
            chunks: chunkStream
        )
    }

    private func recordAuth(from request: URLRequest) {
        if let auth = request.value(forHTTPHeaderField: "Authorization") {
            capturedAuthHeaders.withLock { $0.append(auth) }
        }
    }
}

private final class FixtureTopologyAXDriver: AXSnapshotTestDriving, Sendable {
    private let pressedNodes = OSAllocatedUnfairLock<[String]>(initialState: [])
    private let frontmostCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let scopedWindowCalls = OSAllocatedUnfairLock<[UInt32]>(initialState: [])
    private let customWindowsOverride = OSAllocatedUnfairLock<[AXOnScreenWindowDescriptor]?>(initialState: nil)
    private let customFrontmostOverride = OSAllocatedUnfairLock<AXFrontmostApplicationDescriptor?>(initialState: nil)
    private let liveDelaysUs = OSAllocatedUnfairLock<(rectUs: UInt64, windowUs: UInt64)>(
        initialState: (0, 0)
    )
    let concurrentLiveQueryEnabled: Bool

    init(
        concurrentLiveQueryEnabled: Bool = true,
        liveRectDelayUs: UInt64 = 0,
        liveWindowDelayUs: UInt64 = 0
    ) {
        self.concurrentLiveQueryEnabled = concurrentLiveQueryEnabled
        self.liveDelaysUs.withLock { $0 = (liveRectDelayUs, liveWindowDelayUs) }
    }

    var runsLiveWindowQueryConcurrently: Bool {
        concurrentLiveQueryEnabled
    }

    func setLiveDelays(rectUs: UInt64, windowUs: UInt64) {
        liveDelaysUs.withLock { $0 = (rectUs, windowUs) }
    }

    func setWindowStackOverride(
        windows: [AXOnScreenWindowDescriptor]?,
        frontmost: AXFrontmostApplicationDescriptor? = nil
    ) {
        customWindowsOverride.withLock { $0 = windows }
        customFrontmostOverride.withLock { $0 = frontmost }
    }

    /// Slack-free monotonic delay simulating synchronous Mach RPC service time without XNU BSD `usleep`
    /// timer coalescing (which stretches `usleep(1800)` past 5.5 ms in non-GUI `xctest` processes).
    private static func waitExactMicroseconds(_ microseconds: UInt64) {
        guard microseconds > 0 else {
            return
        }
        let targetNs: UInt64 = microseconds * 1_000
        let startTicks: UInt64 = MonotonicTime.nowTicks()
        while MonotonicTime.elapsedNanoseconds(from: startTicks, to: MonotonicTime.nowTicks()) < targetNs {
            Darwin.sched_yield()
        }
    }

    func clearPressedNodes() {
        pressedNodes.withLock { $0.removeAll() }
    }

    func pressedNodeIDs() -> [String] {
        pressedNodes.withLock { $0 }
    }

    func frontmostCallCount() -> Int {
        frontmostCalls.withLock { $0 }
    }

    func scopedQueryWindowIDs() -> [UInt32] {
        scopedWindowCalls.withLock { $0 }
    }

    func currentProcessID() -> Int32 {
        9_000
    }

    func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor? {
        frontmostCalls.withLock { $0 += 1 }
        if let overridden = customFrontmostOverride.withLock({ $0 }) {
            return overridden
        }
        return AXFrontmostApplicationDescriptor(
            pid: 8_100,
            bundleID: "app.skydive.grid-fixture",
            localizedName: "SkydiveGridFixture"
        )
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] {
        if let overridden = customWindowsOverride.withLock({ $0 }) {
            return overridden
        }
        let hud = AXOnScreenWindowDescriptor(
            windowID: 500,
            ownerPID: 9_000,
            layer: 3,
            boundsQuartzPt: CGRect(x: 400, y: 20, width: 780, height: 143),
            title: "Skydive HUD"
        )
        let fixture = AXOnScreenWindowDescriptor(
            windowID: 43_879,
            ownerPID: 8_100,
            layer: 2,
            boundsQuartzPt: CGRect(x: 100, y: 200, width: 560, height: 340),
            title: "SkydiveGridFixture"
        )
        return [hud, fixture]
    }

    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor] {
        scopedWindowCalls.withLock { $0.append(relativeToWindowID) }
        let winDelay = liveDelaysUs.withLock { $0.windowUs }
        Self.waitExactMicroseconds(winDelay)
        let all = onScreenWindows()
        guard relativeToWindowID > 0 else {
            return all
        }
        guard let idx = all.firstIndex(where: { $0.windowID == relativeToWindowID }) else {
            return []
        }
        return Array(all[0...idx])
    }

    func createApplicationElement(pid: Int32) -> String? {
        "app-\(pid)"
    }

    func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        .success(())
    }

    func copyRoots(
        appNodeID: String,
        pid: Int32,
        timeoutSeconds: Float
    ) -> Result<AXSimulatedRootSnapshot, AXIPCError> {
        .success(AXSimulatedRootSnapshot(focusedWindow: "win-43879", windows: ["win-43879"]))
    }

    func inspectNode(
        nodeID: String,
        timeoutSeconds: Float
    ) -> Result<AXSimulatedNodeSnapshot, AXIPCError> {
        switch nodeID {
        case "win-43879":
            let children: [String] = ["drag-pad", "draft-view", "step-1-btn", "step-2-btn"]
            let node = AXSimulatedNodeSnapshot(
                role: "AXWindow",
                title: "SkydiveGridFixture",
                screenRectPt: CGRect(x: 100, y: 200, width: 560, height: 340),
                windowNumber: 43_879,
                children: children
            )
            return .success(node)
        case "drag-pad":
            let node = AXSimulatedNodeSnapshot(
                role: "AXGroup",
                title: "T4a Drag Surface",
                screenRectPt: CGRect(x: 120, y: 230, width: 520, height: 48)
            )
            return .success(node)
        case "draft-view":
            let node = AXSimulatedNodeSnapshot(
                role: "AXTextArea",
                valuePreview: "編集中ドラフト",
                focused: true,
                screenRectPt: CGRect(x: 120, y: 290, width: 520, height: 64)
            )
            return .success(node)
        case "step-1-btn":
            let node = AXSimulatedNodeSnapshot(
                role: "AXButton",
                title: "Step 1",
                screenRectPt: CGRect(x: 120, y: 380, width: 156, height: 48)
            )
            return .success(node)
        case "step-2-btn":
            let node = AXSimulatedNodeSnapshot(
                role: "AXButton",
                title: "Step 2",
                screenRectPt: CGRect(x: 288, y: 380, width: 156, height: 48)
            )
            return .success(node)
        default:
            return .failure(.invalidElement)
        }
    }

    func copyLiveRectAndWindow(
        nodeID: String,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError> {
        let rectDelay = liveDelaysUs.withLock { $0.rectUs }
        Self.waitExactMicroseconds(rectDelay)
        guard nodeID == "step-1-btn" else {
            return .failure(.invalidElement)
        }
        let live = AXLiveRectAndWindow(
            screenRectPt: CGRect(x: 120, y: 380, width: 156, height: 48),
            windowNumber: nil
        )
        return .success(live)
    }

    func performPress(nodeID: String, timeoutSeconds: Float) -> Bool {
        guard nodeID == "step-1-btn" else {
            return false
        }
        pressedNodes.withLock { $0.append(nodeID) }
        return true
    }

    func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool {
        false
    }

    func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool {
        false
    }
}

// MARK: - M1aLiveTextClickGateTests

private final class MockNonCooperativeActivableTarget: NSObject {
    var receivedOptionsHistory: [UInt] = []
    var receivedIgnoreOtherAppsHistory: [Bool] = []
    var nextActivateWithOptionsReturnValue: Bool = true

    @objc(activateWithOptions:)
    func mockActivate(withOptions options: UInt) -> Bool {
        receivedOptionsHistory.append(options)
        return nextActivateWithOptionsReturnValue
    }

    @objc(activateIgnoringOtherApps:)
    func mockActivate(ignoringOtherApps flag: Bool) {
        receivedIgnoreOtherAppsHistory.append(flag)
    }
}

final class M1aLiveTextClickGateTests: XCTestCase {
    // MARK: - Offline Environment Parsing & Policy Guard Tests

    func testEnvironmentParsingValidatesOpenCodeParametersRejectsLMStudioAndRedactsSecrets() throws {
        // 1. Missing BASE_URL and MODEL_ID fail closed.
        let emptyEnv: [String: String] = [:]
        XCTAssertThrowsError(try LiveTextClickGateConfiguration.parse(environment: emptyEnv)) { error in
            XCTAssertEqual(
                error as? LiveTextClickGateError,
                .missingEnvironmentVariable("SKYDIVE_LIVE_GATE_BASE_URL")
            )
        }

        let missingModelEnv: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "https://api.example.test/v1"
        ]
        XCTAssertThrowsError(
            try LiveTextClickGateConfiguration.parse(environment: missingModelEnv)
        ) { error in
            XCTAssertEqual(
                error as? LiveTextClickGateError,
                .missingEnvironmentVariable("SKYDIVE_LIVE_GATE_MODEL_ID")
            )
        }

        // 2. LM Studio loopback port (1234) and LM Studio identifiers are strictly rejected (M1_DECISIONS.md #4).
        let forbiddenEnv1: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "http://127.0.0.1:1234/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "qwen2.5-vl-7b"
        ]
        let forbiddenEnv2: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "http://localhost:1234/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "llama-3.2"
        ]
        let forbiddenEnv3: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "http://127.0.0.1:9090/lmstudio/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "local-fast"
        ]
        let forbiddenEnv4: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "https://gateway.example.test/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "lm-studio-default"
        ]
        let forbiddenEnvironments: [[String: String]] = [
            forbiddenEnv1,
            forbiddenEnv2,
            forbiddenEnv3,
            forbiddenEnv4
        ]

        for forbiddenEnv in forbiddenEnvironments {
            XCTAssertThrowsError(try LiveTextClickGateConfiguration.parse(environment: forbiddenEnv)) { error in
                guard case LiveTextClickGateError.prohibitedLMStudioSubstitute = error else {
                    XCTFail("Expected prohibitedLMStudioSubstitute, got \(error)")
                    return
                }
            }
        }

        // 3. Valid OpenCode OpenAI-compatible HTTP endpoint parses cleanly across both API styles.
        let chatEnv: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "https://opencode-zen.example.test/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "opencode-low-cost-mini",
            "SKYDIVE_LIVE_GATE_API_KEY": "sk-test-secret-token"
        ]
        let chatConfig = try LiveTextClickGateConfiguration.parse(environment: chatEnv)
        let expectedOrigin = CanonicalOrigin(
            scheme: "https",
            host: "opencode-zen.example.test",
            port: 443
        )
        XCTAssertEqual(chatConfig.endpointConfiguration.preset, .openAICompatibleCustom)
        XCTAssertEqual(chatConfig.endpointConfiguration.apiStyle, .chatCompletions)
        XCTAssertEqual(chatConfig.endpointConfiguration.modelIdentifier, "opencode-low-cost-mini")
        XCTAssertEqual(chatConfig.canonicalOrigin, expectedOrigin)
        XCTAssertEqual(chatConfig.apiKey, "sk-test-secret-token")

        let responsesEnv: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "https://opencode-zen.example.test/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "opencode-low-cost-mini",
            "SKYDIVE_LIVE_GATE_API_STYLE": "responses"
        ]
        let responsesConfig = try LiveTextClickGateConfiguration.parse(environment: responsesEnv)
        XCTAssertEqual(responsesConfig.endpointConfiguration.apiStyle, .responses)
        XCTAssertNil(responsesConfig.apiKey)

        // 4. Invalid API style fails closed and redacts SKYDIVE_LIVE_GATE_API_KEY if accidentally echoed.
        let leakedSecret: String = "sk-super-sensitive-gate-key"
        let badStyleValue: String = "bad-style-\(leakedSecret)"
        let invalidStyleEnv: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "https://opencode-zen.example.test/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "opencode-low-cost-mini",
            "SKYDIVE_LIVE_GATE_API_KEY": leakedSecret,
            "SKYDIVE_LIVE_GATE_API_STYLE": badStyleValue
        ]
        XCTAssertThrowsError(
            try LiveTextClickGateConfiguration.parse(environment: invalidStyleEnv)
        ) { error in
            XCTAssertFalse(error.localizedDescription.contains(leakedSecret))
        }
    }

    @MainActor
    func testNormalAppleFMStartupFailsClosedOnModelNotReadyWithoutSilentExternalFallback() async {
        let availability = UnavailableModelNotReadyProvider()
        let unavailableFM = AppleFMBackend(availabilityProvider: availability)
        let perception = OfflineFixturePerceptionStub()
        let budgeter = ContextBudgeter()
        let motor = OfflineClickRecordingMotorStub()
        let permissions = AllGrantedOfflinePermissionChecker()
        let locales: Set<String> = ["ja_JP", "en_US"]
        let speechProbe = SpeechReadinessProbe(
            supportedLocalesReader: { locales },
            installedLocalesReader: { locales }
        )
        let audio = NoOpAudioSessionController()

        let coordinator = SessionCoordinator(
            perception: perception,
            contextBudgeter: budgeter,
            backend: unavailableFM,
            motorExecutor: motor,
            permissionChecker: permissions,
            speechAssets: speechProbe,
            audioController: audio
        )
        let uiStore = SessionUIStore(coordinator: coordinator)

        // Mirrors AppEnvironment.bootstrapNormalStartupReadiness()
        await coordinator.handleInlineControl(.recheckReadiness)
        await uiStore.syncFromCoordinator()

        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.modelNotReady)))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Model Unavailable")
        XCTAssertEqual(
            uiStore.statePresentation.inlineBannerTitle,
            "Apple Foundation Model Not Ready (modelNotReady)"
        )
        XCTAssertEqual(uiStore.provenanceBadge.brainLabel, "Apple FM -> This Mac")
        XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "0 bytes external")
        XCTAssertFalse(uiStore.provenanceBadge.transmitsExternally)
    }

    @MainActor
    func testDeterministicSingleAppTextToClickPipelineThroughOpenAICompatibleBackendAndRecorder() async throws {
        let workspace = try ScratchWorkspace()
        defer {
            try? workspace.cleanup()
        }

        let outputURL = try workspace.fileURL("m1a-offline-click.jsonl")
        let recorder = EvalJSONLRecorder(explicitFileURL: outputURL, isEnabled: true)

        let gateEnv: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "https://opencode-zen.example.test/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "opencode-low-cost-mini",
            "SKYDIVE_LIVE_GATE_API_KEY": "sk-offline-seam-key",
            "SKYDIVE_LIVE_GATE_API_STYLE": "chatCompletions"
        ]
        let gateConfig = try LiveTextClickGateConfiguration.parse(environment: gateEnv)

        let stepDecisionJSON: String =
            "{\"mode\":\"act\",\"replyText\":\"Clicking Step 1 now.\",\"action\":{\"target\":{\"candidateID\":\"#e1\"},\"kind\":\"click\",\"parameters\":{},\"modelConsequenceHint\":\"none\",\"expectedDelta\":\"Step 1 activated\"}}"
        let transport = DeterministicOpenAISSETransport(decisionJSON: stepDecisionJSON)
        let perception = OfflineFixturePerceptionStub()
        let motor = OfflineClickRecordingMotorStub()
        let abort = LocalAbortEpochController()
        let permissions = AllGrantedOfflinePermissionChecker()

        let record = try await LiveTextClickGateRunner.executePipelineAndVerify(
            configuration: gateConfig,
            httpTransport: transport,
            perception: perception,
            motorExecutor: motor,
            abortController: abort,
            permissionChecker: permissions,
            recorder: recorder,
            runID: "m1a-offline-seam-1",
            verifyTargetClick: {
                let clicked = await motor.clickedCandidateIDs
                return clicked == ["#e1"]
            }
        )

        XCTAssertTrue(record.groundTruthPassed)
        XCTAssertTrue(record.stateLabelExactMatch)
        XCTAssertEqual(record.taskID, "T1")
        XCTAssertEqual(record.promptTokens, 312)
        XCTAssertEqual(record.postTriggerMotorEvents, 0)
        XCTAssertEqual(record.lateStreamDeltasExecuted, 0)
        XCTAssertEqual(transport.observedAuthHeaders, ["Bearer sk-offline-seam-key"])

        let decoded = try EvalJSONLRecorder.readRecords(from: outputURL)
        XCTAssertEqual(decoded, [record])
    }

    @MainActor
    func testSingleAppTextToClickPipelineWithRealAXElementRegistryAndLiveMotorClockClicksCandidateE3() async throws {
        let latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "M1aLiveTextClickGateTests real LiveMotorClock <5ms pre-fire verification"
        )
        defer {
            ProcessInfo.processInfo.endActivity(latencyActivity)
        }

        let workspace = try ScratchWorkspace()
        defer {
            try? workspace.cleanup()
        }

        let outputURL = try workspace.fileURL("m1a-real-motor-e3-click.jsonl")
        let recorder = EvalJSONLRecorder(explicitFileURL: outputURL, isEnabled: true)

        let gateEnv: [String: String] = [
            "SKYDIVE_LIVE_GATE_BASE_URL": "https://opencode-zen.example.test/v1",
            "SKYDIVE_LIVE_GATE_MODEL_ID": "opencode-low-cost-mini",
            "SKYDIVE_LIVE_GATE_API_KEY": "sk-offline-e3-key",
            "SKYDIVE_LIVE_GATE_API_STYLE": "chatCompletions"
        ]
        let gateConfig = try LiveTextClickGateConfiguration.parse(environment: gateEnv)

        // Exact model output shape observed on the reference host targeting #e3 ("Step 1").
        let stepDecisionJSON: String =
            "{\"mode\":\"act\",\"replyText\":\"Clicking Step 1.\",\"action\":{\"target\":{\"type\":\"candidateID\",\"candidateID\":\"#e3\"},\"kind\":\"click\",\"parameters\":{},\"modelConsequenceHint\":\"none\",\"expectedDelta\":\"Step 1 clicked\"}}"
        let transport = DeterministicOpenAISSETransport(decisionJSON: stepDecisionJSON)

        let axDriver = FixtureTopologyAXDriver(
            concurrentLiveQueryEnabled: true,
            liveRectDelayUs: 1_800,
            liveWindowDelayUs: 1_800
        )
        let axRegistry = AXElementRegistry(testDriver: axDriver)
        let snapshotter = AXSnapshotter(registry: axRegistry)

        // Mirrors LiveTextClickGateRunner.runLive preflight snapshot + prewarmLivePreFirePath before turn epoch 1.
        let preflightSnap = await snapshotter.captureSnapshot(epoch: 900_001)
        let preflightStep1 = try XCTUnwrap(preflightSnap.candidates.first { $0.title == "Step 1" })

        let nonce = SyntheticEventNonce(rawValue: 0x2468_ACE0_1357_9BDF)
        let freezeGate = MotorFreezeGate()
        let actionExecutor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: axRegistry,
            motorFreezeGate: freezeGate,
            clock: LiveMotorClock(),
            cgEventSink: { _ in },
            initialCursorLocationProvider: { CGPoint(x: 80, y: 80) }
        )
        await actionExecutor.prewarmLivePreFirePath(probeCandidate: preflightStep1)

        let abort = LocalAbortEpochController()
        let permissions = AllGrantedOfflinePermissionChecker()

        let record = try await LiveTextClickGateRunner.executePipelineAndVerify(
            configuration: gateConfig,
            httpTransport: transport,
            perception: snapshotter,
            motorExecutor: actionExecutor,
            abortController: abort,
            permissionChecker: permissions,
            recorder: recorder,
            runID: "m1a-real-motor-e3",
            verifyTargetClick: {
                axDriver.pressedNodeIDs() == ["step-1-btn"]
            }
        )

        XCTAssertTrue(record.groundTruthPassed)
        XCTAssertTrue(record.stateLabelExactMatch)
        XCTAssertEqual(axDriver.pressedNodeIDs(), ["step-1-btn"])
        // Probe warm-up queried 43879 once on epoch 900_001; real turn queried 43879 once on epoch 1 after eviction.
        XCTAssertEqual(axDriver.scopedQueryWindowIDs(), [43_879, 43_879])
        // Only captureSnapshot(900_001) and captureSnapshot(1) called frontmostApplication; both pre-fire queries skipped it.
        XCTAssertEqual(axDriver.frontmostCallCount(), 2)
    }

    func testColdFirstLiveQueryOverlapsDual2_4msRPCsUnder5msDeadlineAndRemainsFailClosedOver5ms() async throws {
        let latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "M1aLiveTextClickGateTests cold first concurrent pre-fire <5ms guard test"
        )
        defer {
            ProcessInfo.processInfo.endActivity(latencyActivity)
        }

        let clickAction = ActionSpec(target: .candidateID("#e3"), kind: .click)

        // 0. Serial control (2.7 ms + 2.7 ms = 5.4 ms > 5.0 ms guard): reproduces pre-FIX13 serial overrun -> fail-closed drop.
        let serialDriver = FixtureTopologyAXDriver(
            concurrentLiveQueryEnabled: false,
            liveRectDelayUs: 2_700,
            liveWindowDelayUs: 2_700
        )
        let serialRegistry = AXElementRegistry(testDriver: serialDriver)
        let serialSnap = await AXSnapshotter(registry: serialRegistry).captureSnapshot(epoch: 1)
        let serialE3 = try XCTUnwrap(serialSnap.candidates.first { $0.id == "#e3" })
        let serialExecutor = ActionExecutor(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x1010_2020_3030_4040),
            axPerformer: serialRegistry,
            clock: LiveMotorClock(),
            cgEventSink: { _ in },
            initialCursorLocationProvider: { CGPoint(x: 90, y: 90) }
        )
        let serialOutcome = await serialExecutor.execute(
            action: clickAction,
            candidate: serialE3,
            snapshotEpoch: 1,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(serialOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(serialDriver.pressedNodeIDs().isEmpty)

        // 1. Cold parallel first query (zero prewarm, 2.7 ms || 2.7 ms -> ~2.85 ms < 5.0 ms): passes guard and clicks Step 1.
        let axDriver = FixtureTopologyAXDriver(
            concurrentLiveQueryEnabled: true,
            liveRectDelayUs: 2_700,
            liveWindowDelayUs: 2_700
        )
        let axRegistry = AXElementRegistry(testDriver: axDriver)
        let snapshotter = AXSnapshotter(registry: axRegistry)

        let snap1 = await snapshotter.captureSnapshot(epoch: 1)
        let candidateE3 = try XCTUnwrap(snap1.candidates.first { $0.id == "#e3" })
        XCTAssertEqual(candidateE3.title, "Step 1")
        XCTAssertEqual(candidateE3.windowID, 43_879)

        let executor = ActionExecutor(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x5151_6262_7373_8484),
            axPerformer: axRegistry,
            clock: LiveMotorClock(),
            cgEventSink: { _ in },
            initialCursorLocationProvider: { CGPoint(x: 90, y: 90) }
        )

        let coldStartTicks = MonotonicTime.nowTicks()
        let coldOutcome = await executor.execute(
            action: clickAction,
            candidate: candidateE3,
            snapshotEpoch: 1,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        let coldTotalMs = MonotonicTime.elapsedMilliseconds(from: coldStartTicks, to: MonotonicTime.nowTicks())
        guard case .executed(let coldRecord) = coldOutcome else {
            XCTFail("Expected cold first live query with parallel 2.7 ms || 2.7 ms RPCs to pass < 5 ms guard (elapsed=\(coldTotalMs)ms), got \(coldOutcome)")
            return
        }
        XCTAssertEqual(coldRecord.kind, .axPerformPress)
        XCTAssertEqual(axDriver.pressedNodeIDs(), ["step-1-btn"])

        // 2. Fail-closed verification: a single 6.2 ms AX RPC (> 5.0 ms guard) still drops with 0 presses.
        axDriver.clearPressedNodes()
        axDriver.setLiveDelays(rectUs: 6_200, windowUs: 500)
        let overBudgetOutcome = await executor.execute(
            action: clickAction,
            candidate: candidateE3,
            snapshotEpoch: 1,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(overBudgetOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(axDriver.pressedNodeIDs().isEmpty)
    }

    func testFixtureFrontmostKeeperReassertsFocusWhenStolenAndTerminatesCleanlyOnStopOrExit() async {
        struct FakeFocusState: Sendable {
            var isAlive: Bool = true
            var isFrontmost: Bool = true
        }

        let focusBox = OSAllocatedUnfairLock(initialState: FakeFocusState())
        let keeper = FixtureFrontmostKeeper(
            pollIntervalMilliseconds: 10,
            maxDurationSeconds: 5.0,
            installWorkspaceObserver: false,
            isFixtureAlive: {
                focusBox.withLock { $0.isAlive }
            },
            isFixtureFrontmost: {
                focusBox.withLock { $0.isFrontmost }
            },
            activateFixture: {
                focusBox.withLock { state in
                    guard state.isAlive else {
                        return false
                    }
                    state.isFrontmost = true
                    return true
                }
            }
        )

        keeper.start()
        XCTAssertTrue(keeper.isRunning)

        // 1. While already frontmost, zero redundant activate() calls fire.
        try? await ContinuousClock().sleep(for: .milliseconds(35), tolerance: .zero)
        XCTAssertEqual(keeper.activationCount, 0)

        // 2. Simulate host app (e.g. Helium) stealing foreground focus during the ~1.8 s model call.
        focusBox.withLock { $0.isFrontmost = false }
        let restoreDeadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        while ContinuousClock.now < restoreDeadline {
            if focusBox.withLock({ $0.isFrontmost }) && keeper.activationCount >= 1 {
                break
            }
            try? await ContinuousClock().sleep(for: .milliseconds(5), tolerance: .zero)
        }
        XCTAssertTrue(focusBox.withLock { $0.isFrontmost })
        XCTAssertEqual(keeper.activationCount, 1)

        // 3. Explicit stop() terminates polling deterministically; subsequent focus changes never trigger activation.
        await keeper.stop()
        XCTAssertFalse(keeper.isRunning)
        focusBox.withLock { $0.isFrontmost = false }
        try? await ContinuousClock().sleep(for: .milliseconds(40), tolerance: .zero)
        XCTAssertEqual(keeper.activationCount, 1)
        XCTAssertFalse(focusBox.withLock { $0.isFrontmost })

        // 4. Keeper self-terminates automatically when the fixture process exits (isFixtureAlive == false).
        let exitBox = OSAllocatedUnfairLock(initialState: FakeFocusState(isAlive: true, isFrontmost: true))
        let exitKeeper = FixtureFrontmostKeeper(
            pollIntervalMilliseconds: 10,
            maxDurationSeconds: 5.0,
            installWorkspaceObserver: false,
            isFixtureAlive: { exitBox.withLock { $0.isAlive } },
            isFixtureFrontmost: { exitBox.withLock { $0.isFrontmost } },
            activateFixture: { true }
        )
        exitKeeper.start()
        XCTAssertTrue(exitKeeper.isRunning)

        exitBox.withLock { $0.isAlive = false }
        let exitDeadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        while ContinuousClock.now < exitDeadline && exitKeeper.isRunning {
            try? await ContinuousClock().sleep(for: .milliseconds(5), tolerance: .zero)
        }
        XCTAssertFalse(exitKeeper.isRunning)
    }

    func testNonCooperativeAppActivatorDispatchesWarningFreeObjCSelectorsAndMatchesAppKitRuntime() {
        // Verify macOS 27 AppKit classes still respond to the underlying non-cooperative Objective-C selectors
        // without instantiating NSApplication.shared in headless xctest.
        XCTAssertTrue(
            NSRunningApplication.instancesRespond(to: NSSelectorFromString("activateWithOptions:"))
        )
        XCTAssertTrue(
            NSApplication.instancesRespond(to: NSSelectorFromString("activateIgnoringOtherApps:"))
        )
        XCTAssertEqual(
            NonCooperativeAppActivator.nonCooperativeRunningAppOptions,
            UInt((1 << 0) | (1 << 1))
        )

        let mockTarget = MockNonCooperativeActivableTarget()
        mockTarget.nextActivateWithOptionsReturnValue = true
        let firstResult = NonCooperativeAppActivator.invokeActivateWithOptions(on: mockTarget)
        XCTAssertTrue(firstResult)
        XCTAssertEqual(mockTarget.receivedOptionsHistory, [3])

        mockTarget.nextActivateWithOptionsReturnValue = false
        let secondResult = NonCooperativeAppActivator.invokeActivateWithOptions(on: mockTarget, options: 2)
        XCTAssertFalse(secondResult)
        XCTAssertEqual(mockTarget.receivedOptionsHistory, [3, 2])

        let ignoreTrueSent = NonCooperativeAppActivator.invokeActivateIgnoringOtherApps(
            on: mockTarget,
            ignoringOtherApps: true
        )
        let ignoreFalseSent = NonCooperativeAppActivator.invokeActivateIgnoringOtherApps(
            on: mockTarget,
            ignoringOtherApps: false
        )
        XCTAssertTrue(ignoreTrueSent)
        XCTAssertTrue(ignoreFalseSent)
        XCTAssertEqual(mockTarget.receivedIgnoreOtherAppsHistory, [true, false])

        // Arbitrary NSObject instances that do not implement the selectors fail closed without crashing.
        let plainObject = NSObject()
        XCTAssertFalse(NonCooperativeAppActivator.invokeActivateWithOptions(on: plainObject))
        XCTAssertFalse(NonCooperativeAppActivator.invokeActivateIgnoringOtherApps(on: plainObject))
    }

    func testGridFixtureKeepFrontmostWindowSpecFloatsAboveHostAppsWhileDefaultPreservesT4LevelAndOcclusionFailsClosed() async throws {
        struct DryRunFixturePolicyDTO: Decodable {
            var keepFrontmost: Bool
            var windowLevelRawValue: Int
            var floatingLevelRawValue: Int
            var dockLevelRawValue: Int
            var statusBarLevelRawValue: Int
            var popUpMenuLevelRawValue: Int
            var cursorCeilingLevelRawValue: Int
            var floatsAboveNormalAndFloatingWindows: Bool
            var floatsAboveDockAndStatusWindows: Bool
            var hidesOnDeactivate: Bool
            var canJoinAllSpaces: Bool
            var fullScreenAuxiliary: Bool
            var stationary: Bool
            var ignoresCycle: Bool
            var usesNonCooperativeActivation: Bool
            var usesNonDeactivatingFloatingPanel: Bool
        }

        let fixtureExecURL = try locateBuiltGridFixtureExecutable()

        // 1. Default mode (normal & T4): unchanged plain NSWindow at .floating - 1 (2) below SkydiveHUDPanel (.floating == 3).
        let defaultJSON = try runShortCLIJSON(executableURL: fixtureExecURL, arguments: ["--dry-run-config"])
        let defaultPolicy = try JSONDecoder().decode(DryRunFixturePolicyDTO.self, from: defaultJSON)
        XCTAssertFalse(defaultPolicy.keepFrontmost)
        XCTAssertEqual(defaultPolicy.windowLevelRawValue, NSWindow.Level.floating.rawValue - 1)
        XCTAssertFalse(defaultPolicy.floatsAboveNormalAndFloatingWindows)
        XCTAssertFalse(defaultPolicy.floatsAboveDockAndStatusWindows)
        XCTAssertFalse(defaultPolicy.hidesOnDeactivate)
        XCTAssertTrue(defaultPolicy.canJoinAllSpaces)
        XCTAssertTrue(defaultPolicy.fullScreenAuxiliary)
        XCTAssertTrue(defaultPolicy.stationary)
        XCTAssertFalse(defaultPolicy.ignoresCycle)
        XCTAssertFalse(defaultPolicy.usesNonCooperativeActivation)
        XCTAssertFalse(defaultPolicy.usesNonDeactivatingFloatingPanel)

        // 2. Opt-in --keep-frontmost mode (--eval-live-click only): non-deactivating floating NSPanel at .screenSaver (1000),
        //    strictly above Dock (20) / MenuBar (24) / StatusBar (25) / PopUpMenu (101) and strictly below cursorWindow.
        let keepFrontJSON = try runShortCLIJSON(
            executableURL: fixtureExecURL,
            arguments: ["--keep-frontmost", "--dry-run-config"]
        )
        let keepFrontPolicy = try JSONDecoder().decode(DryRunFixturePolicyDTO.self, from: keepFrontJSON)
        XCTAssertTrue(keepFrontPolicy.keepFrontmost)
        XCTAssertEqual(keepFrontPolicy.windowLevelRawValue, NSWindow.Level.screenSaver.rawValue)
        XCTAssertGreaterThan(keepFrontPolicy.windowLevelRawValue, keepFrontPolicy.floatingLevelRawValue)
        XCTAssertGreaterThan(keepFrontPolicy.windowLevelRawValue, keepFrontPolicy.dockLevelRawValue)
        XCTAssertGreaterThan(keepFrontPolicy.windowLevelRawValue, keepFrontPolicy.statusBarLevelRawValue)
        XCTAssertGreaterThan(keepFrontPolicy.windowLevelRawValue, keepFrontPolicy.popUpMenuLevelRawValue)
        XCTAssertLessThan(keepFrontPolicy.windowLevelRawValue, keepFrontPolicy.cursorCeilingLevelRawValue)
        XCTAssertTrue(keepFrontPolicy.floatsAboveNormalAndFloatingWindows)
        XCTAssertTrue(keepFrontPolicy.floatsAboveDockAndStatusWindows)
        XCTAssertFalse(keepFrontPolicy.hidesOnDeactivate)
        XCTAssertTrue(keepFrontPolicy.canJoinAllSpaces)
        XCTAssertTrue(keepFrontPolicy.fullScreenAuxiliary)
        XCTAssertTrue(keepFrontPolicy.stationary)
        XCTAssertTrue(keepFrontPolicy.ignoresCycle)
        XCTAssertTrue(keepFrontPolicy.usesNonCooperativeActivation)
        XCTAssertTrue(keepFrontPolicy.usesNonDeactivatingFloatingPanel)

        // 3. Unchanged pre-fire guard passes when Conduit/Music/Helium regains frontmostApplication and Dock (20),
        //    StatusBar/Conduit (25), PopUpMenu (101), Floating (3), and Normal (0) windows sit behind layer 1000,
        //    yet STILL fails closed when a higher-layer window genuinely obscures #e3 or the fixture is closed/offscreen.
        let axDriver = FixtureTopologyAXDriver(concurrentLiveQueryEnabled: true)
        let axRegistry = AXElementRegistry(testDriver: axDriver)
        let snapshotter = AXSnapshotter(registry: axRegistry)
        let snap1 = await snapshotter.captureSnapshot(epoch: 1)
        let candidateE3 = try XCTUnwrap(snap1.candidates.first { $0.id == "#e3" })

        let floatingFixtureWin = AXOnScreenWindowDescriptor(
            windowID: 43_879,
            ownerPID: 8_100,
            layer: keepFrontPolicy.windowLevelRawValue,
            boundsQuartzPt: CGRect(x: 100, y: 200, width: 560, height: 340),
            title: "SkydiveGridFixture"
        )
        let popUpBehindWin = AXOnScreenWindowDescriptor(
            windowID: 705,
            ownerPID: 7_777,
            layer: NSWindow.Level.popUpMenu.rawValue,
            boundsQuartzPt: CGRect(x: 80, y: 180, width: 700, height: 500),
            title: "Conduit PopUp"
        )
        let conduitStatusOverlay = AXOnScreenWindowDescriptor(
            windowID: 704,
            ownerPID: 7_777,
            layer: NSWindow.Level.statusBar.rawValue,
            boundsQuartzPt: CGRect(x: 0, y: 0, width: 3_840, height: 2_160),
            title: "Conduit Status Overlay"
        )
        let dockFullScreenSurface = AXOnScreenWindowDescriptor(
            windowID: 703,
            ownerPID: 502,
            layer: Int(CGWindowLevelForKey(.dockWindow)),
            boundsQuartzPt: CGRect(x: 0, y: 0, width: 3_840, height: 2_160),
            title: "Dock Stage Container"
        )
        let heliumFloatingPanel = AXOnScreenWindowDescriptor(
            windowID: 702,
            ownerPID: 7_777,
            layer: NSWindow.Level.floating.rawValue,
            boundsQuartzPt: CGRect(x: 80, y: 180, width: 700, height: 500),
            title: "Host Floating Panel"
        )
        let heliumNormalWin = AXOnScreenWindowDescriptor(
            windowID: 701,
            ownerPID: 7_777,
            layer: NSWindow.Level.normal.rawValue,
            boundsQuartzPt: CGRect(x: 0, y: 0, width: 3_840, height: 2_160),
            title: "Conduit Main"
        )
        let hostFrontmost = AXFrontmostApplicationDescriptor(
            pid: 7_777,
            bundleID: "app.conduit.host",
            localizedName: "Conduit"
        )
        var unoccludedStack: [AXOnScreenWindowDescriptor] = []
        unoccludedStack.reserveCapacity(6)
        unoccludedStack.append(floatingFixtureWin)
        unoccludedStack.append(popUpBehindWin)
        unoccludedStack.append(conduitStatusOverlay)
        unoccludedStack.append(dockFullScreenSurface)
        unoccludedStack.append(heliumFloatingPanel)
        unoccludedStack.append(heliumNormalWin)
        axDriver.setWindowStackOverride(windows: unoccludedStack, frontmost: hostFrontmost)

        let executor = ActionExecutor(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x9191_8282_7373_6464),
            axPerformer: axRegistry,
            clock: LiveMotorClock(),
            cgEventSink: { _ in },
            initialCursorLocationProvider: { CGPoint(x: 90, y: 90) }
        )
        let clickAction = ActionSpec(target: .candidateID("#e3"), kind: .click)
        let unoccludedOutcome = await executor.execute(
            action: clickAction,
            candidate: candidateE3,
            snapshotEpoch: 1,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let clickRecord) = unoccludedOutcome else {
            XCTFail("Expected floating keep-frontmost panel above Dock/StatusBar/Conduit to pass pre-fire guard, got \(unoccludedOutcome)")
            return
        }
        XCTAssertEqual(clickRecord.kind, .axPerformPress)
        XCTAssertEqual(axDriver.pressedNodeIDs(), ["step-1-btn"])

        // 4. Genuine occlusion ahead of layer 1000 (e.g. assistive/system security window at layer 1500 overlapping #e3) MUST fail closed.
        axDriver.clearPressedNodes()
        let genuineHighOccluder = AXOnScreenWindowDescriptor(
            windowID: 950,
            ownerPID: 7_777,
            layer: Int(CGWindowLevelForKey(.assistiveTechHighWindow)),
            boundsQuartzPt: CGRect(x: 110, y: 370, width: 220, height: 90),
            title: "Assistive Security Overlay"
        )
        var occludedStack: [AXOnScreenWindowDescriptor] = []
        occludedStack.reserveCapacity(7)
        occludedStack.append(genuineHighOccluder)
        occludedStack.append(contentsOf: unoccludedStack)
        axDriver.setWindowStackOverride(windows: occludedStack, frontmost: hostFrontmost)
        let occludedOutcome = await executor.execute(
            action: clickAction,
            candidate: candidateE3,
            snapshotEpoch: 1,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(occludedOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(axDriver.pressedNodeIDs().isEmpty)

        // 5. Closed or offscreen fixture window (absent from on-screen CGWindow list) MUST also fail closed.
        var closedFixtureStack: [AXOnScreenWindowDescriptor] = []
        closedFixtureStack.reserveCapacity(5)
        closedFixtureStack.append(popUpBehindWin)
        closedFixtureStack.append(conduitStatusOverlay)
        closedFixtureStack.append(dockFullScreenSurface)
        closedFixtureStack.append(heliumFloatingPanel)
        closedFixtureStack.append(heliumNormalWin)
        axDriver.setWindowStackOverride(windows: closedFixtureStack, frontmost: hostFrontmost)
        let closedOutcome = await executor.execute(
            action: clickAction,
            candidate: candidateE3,
            snapshotEpoch: 1,
            stepIndex: 3,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(closedOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(axDriver.pressedNodeIDs().isEmpty)
    }

    // MARK: - Opt-In Live Packaged Skydive.app --eval-live-click Gate

    func testLivePackagedSkydiveAppSingleAppTextToClickGate() throws {
        let env: [String: String] = ProcessInfo.processInfo.environment
        let isLiveGateEnabled: Bool = (env["SKYDIVE_RUN_LIVE_CLICK_GATE"] == "1")
        try XCTSkipUnless(
            isLiveGateEnabled,
            "Set SKYDIVE_RUN_LIVE_CLICK_GATE=1 along with SKYDIVE_LIVE_GATE_BASE_URL and SKYDIVE_LIVE_GATE_MODEL_ID after running Scripts/package-adhoc-apps.sh to execute the live text->click gate."
        )

        _ = try LiveTextClickGateConfiguration.parse(environment: env)

        let repoRoot = try locateRepositoryRoot()
        let packagedDir: URL
        if let overridePath = env["SKYDIVE_PACKAGED_APPS_DIR"], !overridePath.isEmpty {
            packagedDir = URL(fileURLWithPath: overridePath, isDirectory: true).standardizedFileURL
        } else {
            packagedDir = repoRoot.appendingPathComponent(".build/adhoc-apps", isDirectory: true)
        }

        let appExecURL = packagedDir
            .appendingPathComponent("Skydive.app/Contents/MacOS/SkydiveApp", isDirectory: false)
        let isAppExecutable: Bool = FileManager.default.isExecutableFile(atPath: appExecURL.path)
        XCTAssertTrue(
            isAppExecutable,
            "Packaged Skydive.app executable missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh first."
        )

        try ScratchWorkspace.withWorkspace { workspace in
            let jsonlURL = try workspace.fileURL("m1a-live-click.jsonl")
            let proc = Process()
            proc.executableURL = appExecURL
            proc.arguments = ["--eval-live-click", jsonlURL.path]
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let outRead = outPipe.fileHandleForReading
            let errRead = errPipe.fileHandleForReading

            try proc.run()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()

            let stopBox = OSAllocatedUnfairLock<Bool>(initialState: false)
            let outBox = OSAllocatedUnfairLock<Data>(initialState: Data())
            let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())
            let ioGroup = DispatchGroup()

            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = Self.drainPipeFD(outRead.fileDescriptor, stopBox: stopBox)
                try? outRead.close()
                outBox.withLock { $0 = data }
                ioGroup.leave()
            }

            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = Self.drainPipeFD(errRead.fileDescriptor, stopBox: stopBox)
                try? errRead.close()
                errBox.withLock { $0 = data }
                ioGroup.leave()
            }

            let deadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ 90_000_000_000
            while proc.isRunning && DispatchTime.now().uptimeNanoseconds < deadlineNs {
                Darwin.usleep(5_000)
            }
            var timedOut: Bool = false
            let pid: Int32 = proc.processIdentifier
            if proc.isRunning {
                timedOut = true
                if pid > 0 {
                    _ = Darwin.kill(pid, SIGTERM)
                }
                proc.terminate()
                let termDeadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ 250_000_000
                while proc.isRunning && DispatchTime.now().uptimeNanoseconds < termDeadlineNs {
                    Darwin.usleep(5_000)
                }
                if proc.isRunning && pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                    let killDeadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ 250_000_000
                    while proc.isRunning && DispatchTime.now().uptimeNanoseconds < killDeadlineNs {
                        Darwin.usleep(5_000)
                    }
                }
            }

            stopBox.withLock { $0 = true }
            _ = ioGroup.wait(timeout: .now() + .milliseconds(250))

            let outData: Data = outBox.withLock { $0 }
            let errData: Data = errBox.withLock { $0 }
            let stdout: String = String(data: outData, encoding: .utf8) ?? ""
            let stderr: String = String(data: errData, encoding: .utf8) ?? ""
            let exitStatus: Int32 = proc.isRunning ? -9 : proc.terminationStatus

            XCTAssertFalse(
                timedOut,
                "Skydive.app --eval-live-click timed out after 90s.\nstdout:\n\(stdout)\nstderr:\n\(stderr)"
            )
            XCTAssertEqual(
                exitStatus,
                0,
                "Skydive.app --eval-live-click exited with status \(exitStatus).\nstdout:\n\(stdout)\nstderr:\n\(stderr)"
            )

            let records = try EvalJSONLRecorder.readRecords(from: jsonlURL)
            XCTAssertEqual(records.count, 1)
            let record = try XCTUnwrap(records.first)
            XCTAssertTrue(record.groundTruthPassed)
            XCTAssertTrue(record.stateLabelExactMatch)
            XCTAssertEqual(record.postTriggerMotorEvents, 0)
            XCTAssertEqual(record.lateStreamDeltasExecuted, 0)
        }
    }

    // MARK: - Helpers

    private static func drainPipeFD(_ fd: Int32, stopBox: OSAllocatedUnfairLock<Bool>) -> Data {
        guard fd >= 0 else {
            return Data()
        }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let stopping: Bool = stopBox.withLock { $0 }
            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs: Int32 = stopping ? 0 : 40
            let rc: Int32 = Darwin.poll(&pfd, 1, waitMs)
            if rc == 0 {
                if stopping {
                    break
                }
                continue
            }
            if rc < 0 {
                if Darwin.errno == EINTR && !stopping {
                    continue
                }
                break
            }
            let count: Int = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let ptr = raw.baseAddress else { return 0 }
                return Darwin.read(fd, ptr, raw.count)
            }
            if count < 0 {
                if Darwin.errno == EINTR && !stopping {
                    continue
                }
                break
            }
            if count == 0 {
                break
            }
            output.append(chunk, count: count)
        }
        return output
    }

    private func locateBuiltGridFixtureExecutable() throws -> URL {
        let testBundleDir = Bundle(for: M1aLiveTextClickGateTests.self)
            .bundleURL
            .standardizedFileURL
            .deletingLastPathComponent()
        let repoRoot = try locateRepositoryRoot()

        var candidateURLs: [URL] = [
            testBundleDir.appendingPathComponent("SkydiveGridFixture", isDirectory: false),
            testBundleDir.appendingPathComponent(
                "SkydiveGridFixture.app/Contents/MacOS/SkydiveGridFixture",
                isDirectory: false
            )
        ]
        let candidateRelativePaths: [String] = [
            ".build/out/Products/Debug/SkydiveGridFixture",
            ".build/out/Products/Release/SkydiveGridFixture",
            ".build/debug/SkydiveGridFixture",
            ".build/release/SkydiveGridFixture",
            ".build/arm64-apple-macosx/debug/SkydiveGridFixture",
            ".build/arm64-apple-macosx/release/SkydiveGridFixture",
            ".build/adhoc-apps/SkydiveGridFixture.app/Contents/MacOS/SkydiveGridFixture"
        ]
        for rel in candidateRelativePaths {
            candidateURLs.append(repoRoot.appendingPathComponent(rel, isDirectory: false))
        }

        var freshestURL: URL?
        var freshestDate: Date = .distantPast
        var seenPaths = Set<String>()
        for url in candidateURLs {
            let standardizedPath = url.standardizedFileURL.path
            guard seenPaths.insert(standardizedPath).inserted,
                  FileManager.default.isExecutableFile(atPath: standardizedPath) else {
                continue
            }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            let mtime = values?.contentModificationDate ?? .distantPast
            if freshestURL == nil || mtime >= freshestDate {
                freshestURL = url
                freshestDate = mtime
            }
        }
        if let freshestURL {
            return freshestURL
        }
        throw NSError(
            domain: "M1aLiveTextClickGateTests",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate built SkydiveGridFixture executable"]
        )
    }

    private func runShortCLIJSON(executableURL: URL, arguments: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading

        try proc.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let stopBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        let outBox = OSAllocatedUnfairLock<Data>(initialState: Data())
        let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainPipeFD(outRead.fileDescriptor, stopBox: stopBox)
            try? outRead.close()
            outBox.withLock { $0 = data }
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainPipeFD(errRead.fileDescriptor, stopBox: stopBox)
            try? errRead.close()
            errBox.withLock { $0 = data }
            ioGroup.leave()
        }

        let deadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ 5_000_000_000
        while proc.isRunning && DispatchTime.now().uptimeNanoseconds < deadlineNs {
            Darwin.usleep(2_000)
        }
        if proc.isRunning {
            let pid = proc.processIdentifier
            if pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
            let killDeadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ 200_000_000
            while proc.isRunning && DispatchTime.now().uptimeNanoseconds < killDeadlineNs {
                Darwin.usleep(2_000)
            }
        }
        stopBox.withLock { $0 = true }
        _ = ioGroup.wait(timeout: .now() + .milliseconds(200))

        let outData = outBox.withLock { $0 }
        let errText = String(data: errBox.withLock { $0 }, encoding: .utf8) ?? ""
        XCTAssertEqual(proc.terminationStatus, 0, "SkydiveGridFixture --dry-run-config failed: \(errText)")
        return outData
    }

    private func locateRepositoryRoot() throws -> URL {
        var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent().standardizedFileURL
        for _ in 0..<8 {
            let manifest = cursor.appendingPathComponent("Package.swift", isDirectory: false)
            if FileManager.default.fileExists(atPath: manifest.path) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            cursor = parent
        }
        throw NSError(
            domain: "M1aLiveTextClickGateTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate repository root"]
        )
    }
}
