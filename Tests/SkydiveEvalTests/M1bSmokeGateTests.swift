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
import SkydiveUI
import XCTest
import os

// MARK: - Deterministic Offline Test Doubles

private struct UnavailableAppleFMAvailability: AvailabilityProviding, Sendable {
    let reason: ModelUnavailableReason

    init(reason: ModelUnavailableReason = .modelNotReady) {
        self.reason = reason
    }

    func currentAppleFMAvailability() -> Result<Int?, ModelUnavailableReason> {
        .failure(reason)
    }
}

private final class MutableAppleFMDriver: AppleFMRuntimeDriving, Sendable {
    private let availabilityLock: OSAllocatedUnfairLock<Result<Int?, ModelUnavailableReason>>
    private let decisionLock: OSAllocatedUnfairLock<StepDecision>

    init(
        initialAvailability: Result<Int?, ModelUnavailableReason> = .failure(.modelNotReady),
        decision: StepDecision = StepDecision(mode: .done, replyText: "準備完了しました。")
    ) {
        self.availabilityLock = OSAllocatedUnfairLock(initialState: initialAvailability)
        self.decisionLock = OSAllocatedUnfairLock(initialState: decision)
    }

    func setAvailability(_ updated: Result<Int?, ModelUnavailableReason>) {
        availabilityLock.withLock { $0 = updated }
    }

    func currentAvailability() -> Result<Int?, ModelUnavailableReason> {
        availabilityLock.withLock { $0 }
    }

    func supportsVision() -> Bool {
        true
    }

    func countRuntimeTokens(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?
    ) async throws -> Int {
        96
    }

    func streamTurn(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?,
        maxResponseTokens: Int
    ) -> AsyncThrowingStream<AppleFMDriverEvent, Error> {
        let availability = currentAvailability()
        let scripted = decisionLock.withLock { $0 }
        return AsyncThrowingStream { continuation in
            switch availability {
            case .failure(let reason):
                continuation.finish(throwing: ProviderError.modelUnavailable(reason))
            case .success:
                continuation.yield(.completed(scripted, inputTokens: 96))
                continuation.finish()
            }
        }
    }
}

private final class MissingEntitlementKeychainClient: KeychainClient, Sendable {
    private let callCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)

    var secItemCallCount: Int {
        callCountLock.withLock { $0 }
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        callCountLock.withLock { $0 += 1 }
        return KeychainSecretStore.missingEntitlementStatus
    }

    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        callCountLock.withLock { $0 += 1 }
        return KeychainSecretStore.missingEntitlementStatus
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        callCountLock.withLock { $0 += 1 }
        return KeychainSecretStore.missingEntitlementStatus
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        callCountLock.withLock { $0 += 1 }
        return KeychainSecretStore.missingEntitlementStatus
    }
}

private struct PermissionCheckerState: Sendable {
    var grants: [PermissionKind: Bool]
    var hasMicHardware: Bool
    var openedTargets: [SettingsNavigationTarget]
}

private final class ConfigurableSmokePermissionChecker: PermissionChecking, Sendable {
    private let lock: OSAllocatedUnfairLock<PermissionCheckerState>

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
            initialState: PermissionCheckerState(
                grants: grants,
                hasMicHardware: hasMicHardware,
                openedTargets: []
            )
        )
    }

    func setGranted(_ granted: Bool, for kind: PermissionKind) {
        lock.withLock { $0.grants[kind] = granted }
    }

    func openedTargets() -> [SettingsNavigationTarget] {
        lock.withLock { $0.openedTargets }
    }

    func clearOpenedTargets() {
        lock.withLock { $0.openedTargets.removeAll() }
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

private final class RecordingMockHTTPTransport: HTTPTransport, Sendable {
    private let handler: @Sendable (URLRequest) async throws -> HTTPResponseData
    private let requestsLock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

    init(handler: @escaping @Sendable (URLRequest) async throws -> HTTPResponseData) {
        self.handler = handler
    }

    var recordedRequests: [URLRequest] {
        requestsLock.withLock { $0 }
    }

    func clearRequests() {
        requestsLock.withLock { $0.removeAll() }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        requestsLock.withLock { $0.append(request) }
        return try await handler(request)
    }
}

private actor SmokeGatePerceptionStub: PerceptionCapturing {
    private(set) var capturedEpochs: [UInt64] = []

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        capturedEpochs.append(epoch)
        let step1 = CandidateElement(
            id: "#e1",
            snapshotEpoch: epoch,
            pid: 7_100,
            bundleID: "app.skydive.grid-fixture",
            windowID: 301,
            role: "AXButton",
            title: "Step 1",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 120, y: 260, width: 140, height: 40)
        )
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: 7_100,
            frontmostBundleID: "app.skydive.grid-fixture",
            frontmostAppName: "SkydiveGridFixture",
            windowID: 301,
            windowTitle: "SkydiveGridFixture",
            isPartialSnapshot: false,
            candidates: [step1],
            roiCrop: nil
        )
    }
}

private actor SmokeGateMotorStub: MotorExecuting {
    private(set) var executedStepIndices: [Int] = []
    private var suspendDuringExecute: Bool = false
    private var awaitingRelease: Bool = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func setSuspendDuringExecute(_ suspend: Bool) {
        self.suspendDuringExecute = suspend
    }

    func waitForExecuteStart() async {
        if awaitingRelease {
            return
        }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func releaseSuspendedExecute() {
        awaitingRelease = false
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in pending {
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
        if suspendDuringExecute {
            awaitingRelease = true
            let starters = startedWaiters
            startedWaiters.removeAll()
            for starter in starters {
                starter.resume()
            }
            if awaitingRelease {
                await withCheckedContinuation { continuation in
                    releaseWaiters.append(continuation)
                }
            }
        }
        if abortToken.isAborted {
            return .aborted(nil)
        }
        executedStepIndices.append(stepIndex)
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

private actor RecordingAudioSessionSpy: AudioSessionControlling {
    private(set) var startedLocales: [String] = []
    private(set) var stopListeningCount: Int = 0
    private(set) var mutedHistory: [Bool] = []
    private(set) var stopSpeakingCount: Int = 0

    func startListening(localeIdentifier: String) async {
        startedLocales.append(localeIdentifier)
    }

    func stopListening() async {
        stopListeningCount += 1
    }

    func setMicrophoneMuted(_ isMuted: Bool) async {
        mutedHistory.append(isMuted)
    }

    func stopSpeakingImmediately() async {
        stopSpeakingCount += 1
    }
}

// MARK: - Accessibility Tree Inspection Helper

@MainActor
private struct SmokeAXNode {
    let identifier: String
    let role: NSAccessibility.Role?
    let label: String?
    let title: String?
    let valueText: String?
    let element: any NSAccessibilityProtocol

    var effectiveText: String? {
        if let label, !label.isEmpty {
            return label
        }
        if let title, !title.isEmpty {
            return title
        }
        if let valueText, !valueText.isEmpty {
            return valueText
        }
        return nil
    }
}

// MARK: - Comment-Stripping Swift Source Partitioner for Containment Audit

private enum SmokeSourcePartitioner {
    struct Partitioned {
        let codeOnly: String
        let stringLiterals: [String]
    }

    static func partition(_ source: String) -> Partitioned {
        let chars = Array(source)
        var codeOut: [Character] = []
        codeOut.reserveCapacity(chars.count)
        var strings: [String] = []
        var i = 0

        while i < chars.count {
            let ch = chars[i]

            if ch == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                i += 2
                while i < chars.count, chars[i] != "\n" {
                    i += 1
                }
                continue
            }

            if ch == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                var depth = 1
                while i < chars.count, depth > 0 {
                    if chars[i] == "\n" {
                        codeOut.append("\n")
                        i += 1
                    } else if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                        depth += 1
                        i += 2
                    } else if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "/" {
                        depth -= 1
                        i += 2
                    } else {
                        i += 1
                    }
                }
                continue
            }

            if ch == "#" || ch == "\"" {
                var pounds = 0
                var probe = i
                while probe < chars.count, chars[probe] == "#" {
                    pounds += 1
                    probe += 1
                }
                if probe < chars.count, chars[probe] == "\"" {
                    let isTriple = (probe + 2 < chars.count)
                        && chars[probe + 1] == "\""
                        && chars[probe + 2] == "\""
                    i = probe + (isTriple ? 3 : 1)
                    var buf: [Character] = []
                    codeOut.append("\"")
                    codeOut.append("\"")
                    while i < chars.count {
                        if chars[i] == "\\" {
                            var escProbe = i + 1
                            var matched = 0
                            while matched < pounds, escProbe < chars.count, chars[escProbe] == "#" {
                                matched += 1
                                escProbe += 1
                            }
                            if matched == pounds, escProbe < chars.count {
                                buf.append(chars[escProbe])
                                i = escProbe + 1
                                continue
                            }
                        }
                        if isTriple {
                            if chars[i] == "\"",
                               i + 2 < chars.count,
                               chars[i + 1] == "\"",
                               chars[i + 2] == "\"",
                               hasPounds(chars, from: i + 3, count: pounds) {
                                strings.append(String(buf))
                                i += 3 + pounds
                                break
                            }
                        } else if chars[i] == "\"",
                                  hasPounds(chars, from: i + 1, count: pounds) {
                            strings.append(String(buf))
                            i += 1 + pounds
                            break
                        }
                        if chars[i] == "\n" {
                            codeOut.append("\n")
                        }
                        buf.append(chars[i])
                        i += 1
                    }
                    continue
                }
            }

            codeOut.append(ch)
            i += 1
        }

        return Partitioned(codeOnly: String(codeOut), stringLiterals: strings)
    }

    private static func hasPounds(_ chars: [Character], from start: Int, count: Int) -> Bool {
        if count == 0 {
            return true
        }
        guard start + count <= chars.count else {
            return false
        }
        for offset in 0..<count where chars[start + offset] != "#" {
            return false
        }
        return true
    }
}

// MARK: - M1bSmokeGateTests (WS-12 / Gate G1b)

final class M1bSmokeGateTests: XCTestCase {
    // MARK: - 1. First-Launch Apple FM modelNotReady Fail-Closed & Honest -34018 Disclosure

    @MainActor
    func testFirstLaunchAppleFMModelNotReadyFailsClosedWithZeroSilentFallbackAndHonest34018Disclosure() async throws {
        _ = NSApplication.shared

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let configURL = try workspace.fileURL("Skydive/provider-configuration.json")
        let configStore = ProviderConfigurationStore(fileURL: configURL)
        let keychainClient = MissingEntitlementKeychainClient()
        let secretStore = KeychainSecretStore(client: keychainClient)

        let zeroNetworkTransport = RecordingMockHTTPTransport { request in
            XCTFail("First-launch Apple FM default must never issue silent HTTP fallback requests: \(request)")
            return HTTPResponseData(statusCode: 500)
        }

        let ollamaClassifier = OllamaLocalityClassifier(
            transport: zeroNetworkTransport,
            sleep: { _ in }
        )
        let prober = ConnectionCapabilityProber(
            transport: zeroNetworkTransport,
            secretStore: secretStore,
            ollamaClassifier: ollamaClassifier,
            sleep: { _ in }
        )
        let availability = UnavailableAppleFMAvailability(reason: .modelNotReady)
        let backendBuilder = LiveModelBackendBuilder(
            secretStore: secretStore,
            transport: zeroNetworkTransport,
            ollamaClassifier: ollamaClassifier,
            availabilityProvider: availability,
            sleep: { _ in }
        )

        let perception = SmokeGatePerceptionStub()
        let motor = SmokeGateMotorStub()
        let permissions = ConfigurableSmokePermissionChecker()
        let speechProbe = SpeechReadinessProbe(
            supportedLocalesReader: { ["ja_JP", "en_US"] },
            installedLocalesReader: { ["ja_JP", "en_US"] }
        )

        let coordinator = SessionCoordinator(
            configurationStore: configStore,
            backendBuilder: backendBuilder,
            perception: perception,
            contextBudgeter: ContextBudgeter(),
            initialBackend: AppleFMBackend(availabilityProvider: availability),
            motorExecutor: motor,
            permissionChecker: permissions,
            speechAssets: speechProbe,
            audioController: NoOpAudioSessionController(),
            ollamaClassifier: ollamaClassifier,
            capabilityProber: prober,
            availabilityProvider: availability
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        let ownSurfaceBox = OwnSurfaceBox(initialSnapshot: .empty)

        let hudPanel = SkydiveHUDPanel(
            coordinator: uiStore,
            ownSurfaceBox: ownSurfaceBox
        )
        let settingsController = SkydiveSettingsWindowController(
            coordinator: uiStore,
            ownSurfaceBox: ownSurfaceBox
        )
        defer {
            settingsController.closeSettings()
            hudPanel.close()
        }

        // 1. First launch has nil persisted selection -> defaults strictly to Apple FM without writing disk preferences.
        let rawInitialSaved = await configStore.loadSavedSelection()
        XCTAssertNil(rawInitialSaved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path))

        // 2. Startup readiness probe fails closed into `.paused(.modelUnavailable(.modelNotReady))` with zero network calls.
        await coordinator.handleInlineControl(.recheckReadiness)
        await uiStore.syncFromCoordinator()

        let isFirstLaunchDefault = await coordinator.isUsingFirstLaunchModelDefault()
        XCTAssertTrue(isFirstLaunchDefault)
        XCTAssertEqual(uiStore.savedModelSelection, .appleFoundationModels)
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
        XCTAssertEqual(uiStore.provenanceBadge.brainLabel, "Apple FM -> This Mac")
        XCTAssertEqual(uiStore.provenanceBadge.payerLabel, "Local Hardware")
        XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "0 bytes external")
        XCTAssertEqual(uiStore.provenanceBadge.motorEnvironmentLabel, "Local Mac (AX + CGEvent)")
        XCTAssertFalse(uiStore.provenanceBadge.transmitsExternally)
        XCTAssertTrue(zeroNetworkTransport.recordedRequests.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: configURL.path),
            "First-launch Apple FM default must not persist an implicit user model preference"
        )

        // 3. Submitting a user command while `modelNotReady` fails closed with zero motor actions and zero fallback requests.
        uiStore.submitUserText("Step 1 をクリック")
        await uiStore.flushCommands()
        let executedSteps = await motor.executedStepIndices
        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.modelNotReady)))
        XCTAssertTrue(executedSteps.isEmpty)
        XCTAssertTrue(zeroNetworkTransport.recordedRequests.isEmpty)

        // 4. Clicking `[ Select Model… ]` via live SkydiveHUDPanel AX button opens Settings Tab 2 non-modally.
        hudPanel.showHUD(visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let hudRoot = try XCTUnwrap(hudPanel.contentView)
        try pressAXButton(withID: HUDBannerAccessibilityID.selectModel, in: hudRoot)
        await uiStore.flushCommands()

        XCTAssertTrue(settingsController.settingsWindow.isVisible)
        XCTAssertEqual(settingsController.selectedTab, .modelsAndAccounts)
        XCTAssertNil(NSApp?.modalWindow, "Model Picker presentation must never enter a modal loop")
        XCTAssertNil(settingsController.settingsWindow.sheetParent)
        XCTAssertNil(settingsController.settingsWindow.attachedSheet)
        XCTAssertNotNil(ownSurfaceBox.read().settingsRectQuartzPt)

        // Verify passive presets are unselected and honest `-34018` session-memory Keychain disclosure is shown.
        let tab2 = ModelsAccountsSettingsTabDescriptor.resolve(from: uiStore)
        XCTAssertTrue(tab2.modelPicker.appleFMRow.isSelected)
        XCTAssertEqual(
            tab2.modelPicker.endpointRows.map(\.configuration.preset),
            [.lmStudio, .ollama, .mlxLM]
        )
        for row in tab2.modelPicker.endpointRows {
            XCTAssertFalse(row.isSelected, "Passive preset \(row.configuration.displayName) must not auto-select")
        }
        XCTAssertTrue(tab2.keychainDisclosure.disclosureText.contains("-34018"))
    }

    // MARK: - 2. Passive Local Presets Deterministic Mock Probes & Ollama Fail-Closed Gate

    @MainActor
    func testPassiveLocalRuntimePresetsDeterministicMockProbesOllamaFailClosedAndZeroLMStudioAutoSubstitution() async throws {
        // 1. Verify passive preset catalogue invariants and LM Studio live-gate prohibition.
        XCTAssertEqual(LocalRuntimePresets.all.map(\.preset), [.lmStudio, .ollama, .mlxLM])
        for presetDescriptor in LocalRuntimePresets.all {
            XCTAssertFalse(presetDescriptor.isAutoSelectedOnFirstLaunch)
            XCTAssertFalse(presetDescriptor.isPromotedAsAppleFMFallback)
            XCTAssertEqual(presetDescriptor.canonicalOrigin.host, "127.0.0.1")
        }

        XCTAssertThrowsError(
            try LiveTextClickGateConfiguration.parse(
                environment: [
                    "SKYDIVE_LIVE_GATE_BASE_URL": "http://127.0.0.1:1234/v1",
                    "SKYDIVE_LIVE_GATE_MODEL_ID": "qwen2.5-vl-7b"
                ]
            )
        ) { error in
            guard case LiveTextClickGateError.prohibitedLMStudioSubstitute = error else {
                XCTFail("Expected prohibitedLMStudioSubstitute, got \(error)")
                return
            }
        }

        // 2. Deterministic offline HTTPTransport handling LM Studio (:1234), Ollama (:11434), and MLX LM (:8080).
        let localVerifiedDigest = "sha256:9f86d081884c7d659a2feaa0c55ad015"
        let mockTransport = RecordingMockHTTPTransport { request in
            let url = try XCTUnwrap(request.url)
            let port = url.port ?? 80
            let path = url.path

            switch (port, path) {
            case (1_234, "/v1/responses"):
                let body = try XCTUnwrap(request.httpBody)
                let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(json["store"] as? Bool, false)
                return HTTPResponseData(
                    statusCode: 200,
                    body: Data("{\"output_text\":\"{\\\"ok\\\":true}\"}".utf8),
                    url: url
                )

            case (1_234, "/v1/chat/completions"):
                return HTTPResponseData(
                    statusCode: 200,
                    body: Data("{\"choices\":[{\"message\":{\"content\":\"{\\\"ok\\\":true}\"}}]}".utf8),
                    url: url
                )

            case (8_080, "/v1/chat/completions"):
                return HTTPResponseData(
                    statusCode: 200,
                    body: Data("{\"choices\":[{\"message\":{\"content\":\"{\\\"ok\\\":true}\"}}]}".utf8),
                    url: url
                )

            case (11_434, "/api/tags"):
                let tagsPayload = """
                {
                  "models": [
                    {
                      "name": "qwen2.5-vl:7b",
                      "size": 4820000000,
                      "digest": "\(localVerifiedDigest)",
                      "details": { "format": "gguf" }
                    },
                    {
                      "name": "zero-weight:latest",
                      "size": 0,
                      "digest": "\(localVerifiedDigest)"
                    },
                    {
                      "name": "missing-digest:latest",
                      "size": 1024
                    },
                    {
                      "name": "relayed:latest",
                      "size": 2048,
                      "digest": "\(localVerifiedDigest)",
                      "remote_host": "https://ollama.com"
                    }
                  ]
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(tagsPayload.utf8), url: url)

            case (11_434, "/api/show"):
                let body = try XCTUnwrap(request.httpBody)
                let reqJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let modelName = (reqJSON["model"] as? String) ?? ""
                if modelName == "malformed-show:latest" {
                    return HTTPResponseData(statusCode: 200, body: Data("{not-valid-json".utf8), url: url)
                }
                let showPayload = """
                {
                  "details": { "format": "gguf", "family": "qwen2" },
                  "digest": "\(localVerifiedDigest)"
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(showPayload.utf8), url: url)

            case (11_434, "/v1/chat/completions"):
                return HTTPResponseData(
                    statusCode: 200,
                    body: Data("{\"choices\":[{\"message\":{\"content\":\"{\\\"ok\\\":true}\"}}]}".utf8),
                    url: url
                )

            default:
                XCTFail("Unexpected mock HTTP request to \(url.absoluteString)")
                return HTTPResponseData(statusCode: 404, url: url)
            }
        }

        let classifier = OllamaLocalityClassifier(transport: mockTransport, sleep: { _ in })

        // Verify all 5 named DESIGN.md §3.5.3 cloud tags + size==0 + missing digest + remote_host + malformed fail-closed.
        let ollamaBaseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1"))
        for namedCloudTag in [
            "qwen3-coder:480b-cloud",
            "gpt-oss:120b-cloud",
            "gpt-oss:20b-cloud",
            "deepseek-v3.1:671b-cloud",
            "glm-4.6:cloud"
        ] {
            let status = await classifier.classify(baseURL: ollamaBaseURL, modelTag: namedCloudTag)
            guard case .externalOllamaCloud = status else {
                XCTFail("Expected .externalOllamaCloud for \(namedCloudTag), got \(status)")
                return
            }
        }

        let sizeZeroStatus = await classifier.classify(baseURL: ollamaBaseURL, modelTag: "zero-weight:latest")
        guard case .externalOllamaCloud = sizeZeroStatus else {
            XCTFail("Expected .externalOllamaCloud for size == 0, got \(sizeZeroStatus)")
            return
        }

        let missingDigestStatus = await classifier.classify(baseURL: ollamaBaseURL, modelTag: "missing-digest:latest")
        guard case .externalOllamaCloud = missingDigestStatus else {
            XCTFail("Expected .externalOllamaCloud for missing digest, got \(missingDigestStatus)")
            return
        }

        let remoteHostStatus = await classifier.classify(baseURL: ollamaBaseURL, modelTag: "relayed:latest")
        guard case .externalOllamaCloud = remoteHostStatus else {
            XCTFail("Expected .externalOllamaCloud for remote_host relay, got \(remoteHostStatus)")
            return
        }

        let unknownTagStatus = await classifier.classify(baseURL: ollamaBaseURL, modelTag: "malformed-show:latest")
        guard case .externalUnverifiedRoute = unknownTagStatus else {
            XCTFail("Expected fail-closed .externalUnverifiedRoute, got \(unknownTagStatus)")
            return
        }

        let verifiedStatus = await classifier.classify(baseURL: ollamaBaseURL, modelTag: "qwen2.5-vl:7b")
        XCTAssertEqual(verifiedStatus, .verifiedLocal(digest: localVerifiedDigest))

        // 3. Wire full SessionCoordinator + SessionUIStore + ModelPickerInteractionController over mockTransport.
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let configStore = ProviderConfigurationStore(
            fileURL: try workspace.fileURL("provider-configuration.json")
        )
        let secretStore = KeychainSecretStore(client: MissingEntitlementKeychainClient())
        let prober = ConnectionCapabilityProber(
            transport: mockTransport,
            secretStore: secretStore,
            ollamaClassifier: classifier,
            sleep: { _ in }
        )
        let availability = UnavailableAppleFMAvailability(reason: .modelNotReady)
        let builder = LiveModelBackendBuilder(
            secretStore: secretStore,
            transport: mockTransport,
            ollamaClassifier: classifier,
            availabilityProvider: availability,
            sleep: { _ in }
        )

        // Even when LM Studio is saved in endpoints, `.appleFoundationModels` MUST return AppleFMBackend (`modelNotReady`).
        let lmPresetConfig = LocalRuntimePresets.lmStudio.makeEndpointConfiguration(
            modelIdentifier: "local-vlm",
            apiStyle: .responses
        )
        let builtDefault = try await builder.makeBackend(
            for: .appleFoundationModels,
            endpoints: [lmPresetConfig]
        )
        XCTAssertEqual(builtDefault.id, .appleFoundationModels)
        let builtDefaultReadiness = await builtDefault.probeReadiness()
        XCTAssertEqual(builtDefaultReadiness, .unavailable(.modelNotReady))

        let coordinator = SessionCoordinator(
            configurationStore: configStore,
            backendBuilder: builder,
            perception: SmokeGatePerceptionStub(),
            motorExecutor: SmokeGateMotorStub(),
            permissionChecker: ConfigurableSmokePermissionChecker(),
            ollamaClassifier: classifier,
            capabilityProber: prober,
            availabilityProvider: availability
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        let draftState = ModelPickerDraftState()
        let interaction = ModelPickerInteractionController(
            coordinator: uiStore,
            draftState: draftState
        )

        // Probe LM Studio preset via `/v1/responses`.
        uiStore.upsertEndpointConfiguration(lmPresetConfig, apiKey: nil)
        await uiStore.flushCommands()
        let lmRow = try XCTUnwrap(
            ModelPickerDescriptor.resolve(from: uiStore).endpointRows.first { $0.id == lmPresetConfig.id }
        )
        XCTAssertFalse(lmRow.isSelected, "Upserting passive LM Studio preset must not auto-select it")
        interaction.testConnectionAndCapabilities(lmRow)
        await uiStore.flushCommands()

        let lmProbe = try XCTUnwrap(uiStore.latestConnectionProbeResults[lmPresetConfig.id])
        XCTAssertTrue(lmProbe.reachable)
        XCTAssertEqual(lmProbe.httpStatusCode, 200)
        XCTAssertEqual(lmProbe.detectedStructuredOutput, .jsonSchema)
        XCTAssertEqual(lmProbe.detectedAcceptsStillImages, true)
        XCTAssertEqual(lmRow.provenance.sentLabel, "0 bytes external")

        // Probe MLX LM preset (`acceptsStillImages == false` + vision-off & HF download notices).
        let mlxConfig = LocalRuntimePresets.mlxLM.makeEndpointConfiguration(
            modelIdentifier: "mlx-community/Llama-3.2-3B-Instruct-4bit"
        )
        uiStore.upsertEndpointConfiguration(mlxConfig, apiKey: nil)
        await uiStore.flushCommands()
        let mlxRow = try XCTUnwrap(
            ModelPickerDescriptor.resolve(from: uiStore).endpointRows.first { $0.id == mlxConfig.id }
        )
        XCTAssertFalse(mlxRow.effectiveSendStillImages)
        XCTAssertNotNil(mlxRow.mlxVisionOffNotice)
        XCTAssertNotNil(mlxRow.mlxHuggingFaceDownloadNotice)
        interaction.testConnectionAndCapabilities(mlxRow)
        await uiStore.flushCommands()

        let mlxProbe = try XCTUnwrap(uiStore.latestConnectionProbeResults[mlxConfig.id])
        XCTAssertTrue(mlxProbe.reachable)
        XCTAssertEqual(mlxProbe.detectedAcceptsStillImages, false)
        XCTAssertEqual(mlxProbe.detectedStructuredOutput, .jsonSchema)

        // Probe Ollama unacknowledged cloud tag -> blocked BEFORE any `/v1/chat/completions` request.
        let ollamaCloudConfig = LocalRuntimePresets.ollama.makeEndpointConfiguration(
            modelIdentifier: "qwen3-coder:480b-cloud",
            externalRouteAcknowledged: false
        )
        uiStore.upsertEndpointConfiguration(ollamaCloudConfig, apiKey: nil)
        await uiStore.flushCommands()
        mockTransport.clearRequests()

        let cloudRow = try XCTUnwrap(
            ModelPickerDescriptor.resolve(from: uiStore).endpointRows.first { $0.id == ollamaCloudConfig.id }
        )
        XCTAssertEqual(cloudRow.ollamaLocalityBadgeLabel, "External: Ollama Cloud")
        XCTAssertTrue(cloudRow.requiresExternalRouteAcknowledgement)
        XCTAssertFalse(interaction.selectEndpoint(cloudRow))

        interaction.testConnectionAndCapabilities(cloudRow)
        await uiStore.flushCommands()
        let blockedCloudProbe = try XCTUnwrap(uiStore.latestConnectionProbeResults[ollamaCloudConfig.id])
        XCTAssertFalse(blockedCloudProbe.reachable)
        XCTAssertTrue(mockTransport.recordedRequests.isEmpty)

        // Probe verified-local Ollama weights (`qwen2.5-vl:7b`) -> verified local, 0 bytes external, probe succeeds.
        let ollamaLocalConfig = LocalRuntimePresets.ollama.makeEndpointConfiguration(
            modelIdentifier: "qwen2.5-vl:7b",
            externalRouteAcknowledged: false
        )
        uiStore.upsertEndpointConfiguration(ollamaLocalConfig, apiKey: nil)
        await uiStore.flushCommands()
        let localOllamaRow = try XCTUnwrap(
            ModelPickerDescriptor.resolve(from: uiStore).endpointRows.first { $0.id == ollamaLocalConfig.id }
        )
        XCTAssertEqual(localOllamaRow.ollamaLocalityBadgeLabel, "Local Weights Verified")
        XCTAssertFalse(localOllamaRow.requiresExternalRouteAcknowledgement)
        XCTAssertEqual(localOllamaRow.provenance.sentLabel, "0 bytes external")

        interaction.testConnectionAndCapabilities(localOllamaRow)
        await uiStore.flushCommands()
        let localOllamaProbe = try XCTUnwrap(uiStore.latestConnectionProbeResults[ollamaLocalConfig.id])
        XCTAssertTrue(localOllamaProbe.reachable)
        XCTAssertEqual(localOllamaProbe.ollamaLocality, .verifiedLocal(digest: localVerifiedDigest))
    }

    // MARK: - 3. Persisted OpenCode Endpoint Selection Across Relaunch & Non-Modal Sign-In Route

    @MainActor
    func testPersistedOpenCodeEndpointSelectionAcrossRelaunch0600ZeroSecretsOnDiskAndSignInBannerRoute() async throws {
        _ = NSApplication.shared

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let configDir = try workspace.makeSubdirectory("AppSupport/Skydive")
        let configURL = configDir.appendingPathComponent("provider-configuration.json", isDirectory: false)
        let ephemeralSecret = "sk-opencode-ephemeral-gate-secret-7788"

        let openCodeEndpoint = EndpointConfiguration(
            displayName: "OpenCode Low-Cost",
            preset: .openAICompatibleCustom,
            baseURLString: "https://opencode-zen.example.test/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "opencode-low-cost-mini"
        )

        let observedAuthHeaders = OSAllocatedUnfairLock<[String]>(initialState: [])
        let shouldRedirectCrossOrigin = OSAllocatedUnfairLock<Bool>(initialState: false)

        let mockTransport = RecordingMockHTTPTransport { request in
            if let auth = request.value(forHTTPHeaderField: "Authorization") {
                observedAuthHeaders.withLock { $0.append(auth) }
            }
            if shouldRedirectCrossOrigin.withLock({ $0 }) {
                return HTTPResponseData(
                    statusCode: 303,
                    headers: ["Location": "https://untrusted.example.org/v1/chat/completions"],
                    body: Data(),
                    url: request.url
                )
            }

            let rawBody = request.httpBody ?? Data()
            let parsedBody = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any]
            let isStreamingTurn = (parsedBody?["stream"] as? Bool) == true
            if isStreamingTurn {
                let decisionLiteral = "\"{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"OpenCode 応答完了。\\\"}\""
                let sse = "data: {\"id\":\"cmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\(decisionLiteral)}}],\"usage\":{\"prompt_tokens\":144}}\n\ndata: [DONE]\n\n"
                return HTTPResponseData(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: Data(sse.utf8),
                    url: request.url
                )
            }

            return HTTPResponseData(
                statusCode: 200,
                body: Data("{\"choices\":[{\"message\":{\"content\":\"{\\\"ok\\\":true}\"}}]}".utf8),
                url: request.url
            )
        }

        // --- Launch 1: First launch (`modelNotReady`), user saves & selects OpenCode endpoint ---
        do {
            let store1 = ProviderConfigurationStore(fileURL: configURL)
            let secretStore1 = KeychainSecretStore(client: MissingEntitlementKeychainClient())
            let classifier1 = OllamaLocalityClassifier(transport: mockTransport, sleep: { _ in })
            let prober1 = ConnectionCapabilityProber(
                transport: mockTransport,
                secretStore: secretStore1,
                ollamaClassifier: classifier1,
                sleep: { _ in }
            )
            let availability1 = UnavailableAppleFMAvailability(reason: .modelNotReady)
            let builder1 = LiveModelBackendBuilder(
                secretStore: secretStore1,
                transport: mockTransport,
                ollamaClassifier: classifier1,
                availabilityProvider: availability1,
                sleep: { _ in }
            )
            let coordinator1 = SessionCoordinator(
                configurationStore: store1,
                backendBuilder: builder1,
                perception: SmokeGatePerceptionStub(),
                motorExecutor: SmokeGateMotorStub(),
                permissionChecker: ConfigurableSmokePermissionChecker(),
                ollamaClassifier: classifier1,
                capabilityProber: prober1,
                availabilityProvider: availability1
            )
            let uiStore1 = SessionUIStore(coordinator: coordinator1)
            uiStore1.handleInlineControl(.recheckReadiness)
            await uiStore1.flushCommands()
            XCTAssertEqual(uiStore1.sessionState, .paused(.modelUnavailable(.modelNotReady)))

            uiStore1.upsertEndpointConfiguration(openCodeEndpoint, apiKey: ephemeralSecret)
            uiStore1.selectModel(.configuredEndpoint(endpointID: openCodeEndpoint.id))
            await uiStore1.flushCommands()

            XCTAssertEqual(uiStore1.savedModelSelection, .configuredEndpoint(endpointID: openCodeEndpoint.id))
            XCTAssertEqual(uiStore1.sessionState, .paused(.modelChanged))
            XCTAssertEqual(
                uiStore1.provenanceBadge.brainLabel,
                "OpenCode Low-Cost -> opencode-zen.example.test"
            )
            XCTAssertEqual(uiStore1.provenanceBadge.payerLabel, "User API Key")
            XCTAssertEqual(uiStore1.provenanceBadge.formattedSentSummary, "Text + AX/OCR")
            XCTAssertEqual(
                uiStore1.keychainPersistenceMode,
                .sessionEphemeralFallback(reason: "errSecMissingEntitlement (-34018)")
            )

            // Verify `[ Test Connection & Capabilities ]` sends origin-pinned Bearer key & refuses 303 cross-origin redirects.
            uiStore1.testConnectionAndCapabilities(for: openCodeEndpoint.id)
            await uiStore1.flushCommands()
            let passProbe = try XCTUnwrap(uiStore1.latestConnectionProbeResults[openCodeEndpoint.id])
            XCTAssertTrue(passProbe.reachable)
            XCTAssertEqual(passProbe.httpStatusCode, 200)
            XCTAssertTrue(observedAuthHeaders.withLock { $0.contains("Bearer \(ephemeralSecret)") })

            shouldRedirectCrossOrigin.withLock { $0 = true }
            uiStore1.testConnectionAndCapabilities(for: openCodeEndpoint.id)
            await uiStore1.flushCommands()
            let refusedRedirectProbe = try XCTUnwrap(uiStore1.latestConnectionProbeResults[openCodeEndpoint.id])
            XCTAssertFalse(refusedRedirectProbe.reachable)
            XCTAssertEqual(refusedRedirectProbe.httpStatusCode, 303)
            shouldRedirectCrossOrigin.withLock { $0 = false }

            // Verify strict 0600 file permissions and zero secret bytes written to disk.
            var st = Darwin.stat()
            XCTAssertEqual(Darwin.lstat(configURL.path, &st), 0)
            XCTAssertEqual(UInt16(st.st_mode & 0o777), 0o600)
            let rawConfigText = try String(contentsOf: configURL, encoding: .utf8)
            XCTAssertFalse(rawConfigText.contains(ephemeralSecret))
            XCTAssertFalse(rawConfigText.lowercased().contains("apikey"))
        }

        // --- Launch 2: Simulated process relaunch against persisted 0600 provider-configuration.json ---
        let store2 = ProviderConfigurationStore(fileURL: configURL)
        let secretStore2 = KeychainSecretStore(client: MissingEntitlementKeychainClient())
        let classifier2 = OllamaLocalityClassifier(transport: mockTransport, sleep: { _ in })
        let prober2 = ConnectionCapabilityProber(
            transport: mockTransport,
            secretStore: secretStore2,
            ollamaClassifier: classifier2,
            sleep: { _ in }
        )
        let availability2 = UnavailableAppleFMAvailability(reason: .modelNotReady)
        let builder2 = LiveModelBackendBuilder(
            secretStore: secretStore2,
            transport: mockTransport,
            ollamaClassifier: classifier2,
            availabilityProvider: availability2,
            sleep: { _ in }
        )
        let coordinator2 = SessionCoordinator(
            configurationStore: store2,
            backendBuilder: builder2,
            perception: SmokeGatePerceptionStub(),
            motorExecutor: SmokeGateMotorStub(),
            permissionChecker: ConfigurableSmokePermissionChecker(),
            ollamaClassifier: classifier2,
            capabilityProber: prober2,
            availabilityProvider: availability2
        )
        let uiStore2 = SessionUIStore(coordinator: coordinator2)
        let ownSurfaceBox2 = OwnSurfaceBox(initialSnapshot: .empty)
        let hudPanel2 = SkydiveHUDPanel(coordinator: uiStore2, ownSurfaceBox: ownSurfaceBox2)
        let settingsController2 = SkydiveSettingsWindowController(
            coordinator: uiStore2,
            ownSurfaceBox: ownSurfaceBox2
        )
        defer {
            settingsController2.closeSettings()
            hudPanel2.close()
        }

        await coordinator2.handleInlineControl(.recheckReadiness)
        await uiStore2.syncFromCoordinator()

        // Persisted selection restored (`isUsingFirstLaunchModelDefault == false`, zero reversion to Apple FM or LM Studio).
        let isFirstLaunchAfterRelaunch = await coordinator2.isUsingFirstLaunchModelDefault()
        XCTAssertFalse(isFirstLaunchAfterRelaunch)
        XCTAssertEqual(uiStore2.savedModelSelection, .configuredEndpoint(endpointID: openCodeEndpoint.id))
        XCTAssertEqual(uiStore2.endpointConfigurations, [openCodeEndpoint])
        XCTAssertEqual(
            uiStore2.provenanceBadge.brainLabel,
            "OpenCode Low-Cost -> opencode-zen.example.test"
        )

        // Volatile `-34018` session key cleared across relaunch -> pauses honestly in `.paused(.authRequired)`.
        XCTAssertEqual(uiStore2.sessionState, .paused(.authRequired))
        XCTAssertEqual(uiStore2.statePresentation.hudPill, "Paused: Sign-In Required")
        XCTAssertEqual(
            uiStore2.statePresentation.inlineBannerTitle,
            "Authentication Required or Expired"
        )
        XCTAssertEqual(
            uiStore2.statePresentation.controlLabels,
            ["Sign In / Update Key…", "Select Model…"]
        )

        // Pressing `[ Sign In / Update Key… ]` on HUD banner opens Settings Tab 2 non-modally with active endpoint key editor expanded.
        hudPanel2.showHUD(visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let hudRoot2 = try XCTUnwrap(hudPanel2.contentView)
        try pressAXButton(withID: HUDBannerAccessibilityID.signInOrUpdateKey, in: hudRoot2)
        await uiStore2.flushCommands()

        XCTAssertTrue(settingsController2.settingsWindow.isVisible)
        XCTAssertEqual(settingsController2.selectedTab, .modelsAndAccounts)
        XCTAssertEqual(
            settingsController2.viewState.modelPickerDraftState.expandedEditorEndpointID,
            openCodeEndpoint.id
        )
        XCTAssertNil(NSApp?.modalWindow)

        // Re-entering key in volatile session store unblocks readiness and completes a turn cleanly.
        uiStore2.upsertEndpointConfiguration(openCodeEndpoint, apiKey: ephemeralSecret)
        uiStore2.handleInlineControl(.recheckReadiness)
        await uiStore2.flushCommands()
        XCTAssertEqual(uiStore2.sessionState, .idle)

        uiStore2.submitUserText("画面を確認して")
        await uiStore2.flushCommands()
        XCTAssertEqual(uiStore2.sessionState, .idle)
        XCTAssertEqual(uiStore2.transcriptEntries.last?.text, "OpenCode 応答完了。")
    }

    // MARK: - 4. All §6.2 Rows, All 10 Non-Modal HUD Banner Routes & Quartz OwnSurfaceSnapshot

    @MainActor
    func testAllSection6_2M1bReachableRowsExactStringsNonModalBannerRoutesAndQuartzOwnSurfaceRegistration() async throws {
        _ = NSApplication.shared

        // Part A: Verify Quartz OwnSurfaceSnapshot registration across HUD, Settings, and Onboarding using CGMainDisplayID height.
        let hostMainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        XCTAssertEqual(QuartzScreenGeometry.mainDisplayHeightPt(), hostMainDisplayHeight)
        XCTAssertEqual(SkydiveHUDPanel.primaryDisplayHeightPt(), hostMainDisplayHeight)
        XCTAssertEqual(SkydiveSettingsWindow.primaryDisplayHeightPt(), hostMainDisplayHeight)
        XCTAssertEqual(OnboardingWindow.primaryDisplayHeightPt(), hostMainDisplayHeight)

        let fmDriver = MutableAppleFMDriver(initialAvailability: .failure(.modelNotReady))
        let permissions = ConfigurableSmokePermissionChecker()
        let audioSpy = RecordingAudioSessionSpy()
        // Use real SpeechReadinessProbe with controlled locale readers so `requestInstall` exercises the real M1 fail-closed error path.
        let installedLocalesLock = OSAllocatedUnfairLock<Set<String>>(initialState: ["ja_JP", "en_US"])
        let realFailClosedSpeechProbe = SpeechReadinessProbe(
            supportedLocalesReader: { ["ja_JP", "en_US"] },
            installedLocalesReader: { installedLocalesLock.withLock { $0 } }
        )
        let perception = SmokeGatePerceptionStub()
        let motor = SmokeGateMotorStub()
        let abortController = LocalAbortEpochController()

        let coordinator = SessionCoordinator(
            perception: perception,
            contextBudgeter: ContextBudgeter(),
            backend: AppleFMBackend(driver: fmDriver),
            motorExecutor: motor,
            abortController: abortController,
            permissionChecker: permissions,
            speechAssets: realFailClosedSpeechProbe,
            audioController: audioSpy,
            selectedSpeechLocale: "ja_JP"
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.syncFromCoordinator()

        let ownSurfaceBox = OwnSurfaceBox(initialSnapshot: .empty)
        let hudPanel = SkydiveHUDPanel(
            coordinator: uiStore,
            contentRect: NSRect(x: 320, y: 700, width: 780, height: 156),
            ownSurfaceBox: ownSurfaceBox
        )
        let settingsController = SkydiveSettingsWindowController(
            coordinator: uiStore,
            contentRect: NSRect(x: 120, y: 180, width: 780, height: 620),
            ownSurfaceBox: ownSurfaceBox
        )
        let onboardingController = OnboardingWindowController(
            coordinator: uiStore,
            contentRect: NSRect(x: 200, y: 200, width: 660, height: 680),
            ownSurfaceBox: ownSurfaceBox
        )
        defer {
            onboardingController.close()
            settingsController.closeSettings()
            hudPanel.close()
        }

        // Verify HUD pass-through hitTest never traps mouse clicks inside the AX supplement container.
        hudPanel.showHUD(visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let hudRoot = try XCTUnwrap(hudPanel.contentView)
        XCTAssertFalse(hudRoot.needsPanelToBecomeKey)
        hudRoot.layoutSubtreeIfNeeded()
        let hitView = hudRoot.hitTest(NSPoint(x: 40, y: 40))
        XCTAssertNotNil(hitView)
        XCTAssertFalse(String(describing: type(of: hitView!)).contains("HUDAX"))

        // Show Settings and Onboarding simultaneously and verify all 3 global top-left Quartz rects coexist in OwnSurfaceSnapshot.
        settingsController.showSettings(tab: .permissionsAndReadiness, makeKey: false)
        onboardingController.showOnboarding(
            visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 900),
            makeKey: false
        )

        let expectedHUDQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: hudPanel.frame,
            primaryScreenHeightPt: hostMainDisplayHeight
        )
        let expectedSettingsQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: settingsController.settingsWindow.frame,
            primaryScreenHeightPt: hostMainDisplayHeight
        )
        let expectedOnboardingQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: onboardingController.onboardingWindow.frame,
            primaryScreenHeightPt: hostMainDisplayHeight
        )

        let combinedSnapshot = ownSurfaceBox.read()
        XCTAssertEqual(combinedSnapshot.hudRectQuartzPt, expectedHUDQuartz)
        XCTAssertEqual(combinedSnapshot.settingsRectQuartzPt, expectedSettingsQuartz)
        XCTAssertEqual(combinedSnapshot.onboardingRectQuartzPt, expectedOnboardingQuartz)

        onboardingController.dismissOnboarding()
        settingsController.closeSettings()
        XCTAssertNil(ownSurfaceBox.read().onboardingRectQuartzPt)
        XCTAssertNil(ownSurfaceBox.read().settingsRectQuartzPt)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, expectedHUDQuartz)

        // Part B: Verify 100% exact §6.2 strings across all 19 M1b-reachable non-M5 rows (+ all 4 PermissionKinds).
        let expectedRows: [(SessionState, InputModality, String, String?, [String])] = [
            (.idle, .text, "Idle", nil, ["Composer", "Voice Mode (⌘D)", "Model"]),
            (.listening, .voice, "Listening", nil, ["Composer", "Mute Mic", "Text Mode (⌘D)", "Model"]),
            (.muted, .voice, "Muted", nil, ["Composer", "Unmute Mic", "Text Mode (⌘D)", "Model"]),
            (.thinking, .text, "Thinking", nil, ["Stop"]),
            (.acting, .text, "Acting", nil, ["Stop"]),
            (
                .paused(.manualTakeover),
                .text,
                "Paused: Takeover",
                "Manual input detected — task paused.",
                ["Resume", "Stop"]
            ),
            (
                .paused(.modelChanged),
                .text,
                "Paused: Model Changed",
                "Model changed — review destination, then resume.",
                ["Resume", "Stop"]
            ),
            (
                .paused(.visionUnsupported),
                .text,
                "Paused: Vision Unsupported",
                "Selected Model Has No Image Input (Visual Step Blocked)",
                ["Select Model…", "Stop"]
            ),
            (
                .paused(.modelUnavailable(.modelNotReady)),
                .text,
                "Paused: Model Unavailable",
                "Apple Foundation Model Not Ready (modelNotReady)",
                ["Re-check Readiness", "Select Model…"]
            ),
            (
                .paused(.modelUnavailable(.appleIntelligenceNotEnabled)),
                .text,
                "Paused: Model Unavailable",
                "Apple Intelligence Disabled (appleIntelligenceNotEnabled)",
                ["Open System Settings", "Select Model…"]
            ),
            (
                .paused(.modelUnavailable(.deviceNotEligible)),
                .text,
                "Paused: Model Unavailable",
                "Mac Not Eligible for On-Device Model (deviceNotEligible)",
                ["Select Model…"]
            ),
            (
                .paused(.modelUnavailable(.runtimeMissingOrInvalid)),
                .text,
                "Paused: Model Unavailable",
                "Selected Runtime Unavailable, Unsigned, or Uncontainable",
                ["Re-check Readiness", "Select Model…"]
            ),
            (
                .paused(.authRequired),
                .text,
                "Paused: Sign-In Required",
                "Authentication Required or Expired",
                ["Sign In / Update Key…", "Select Model…"]
            ),
            (
                .paused(.quotaOrRateLimited),
                .voice,
                "Paused: Limit Reached",
                "Rate or Plan Quota Limit Reached (Mic & Task Paused)",
                ["Resume", "Resume Task Only (Muted)", "Select Model…"]
            ),
            (
                .paused(.permissionRevoked(.screenRecording)),
                .text,
                "Paused: Permission Needed",
                "Screen Recording Access Required",
                ["Open Privacy Settings", "Resume"]
            ),
            (
                .paused(.permissionRevoked(.accessibility)),
                .text,
                "Paused: Permission Needed",
                "Accessibility Access Required",
                ["Open Privacy Settings", "Resume"]
            ),
            (
                .paused(.permissionRevoked(.inputMonitoring)),
                .text,
                "Paused: Permission Needed",
                "Input Monitoring Access Required",
                ["Open Privacy Settings", "Resume"]
            ),
            (
                .paused(.permissionRevoked(.microphone)),
                .voice,
                "Paused: Permission Needed",
                "Microphone Access Required",
                ["Open Privacy Settings", "Resume"]
            ),
            (
                .paused(.networkError),
                .text,
                "Paused: Network Error",
                "Connection Failed (No Fallback Performed)",
                ["Resume", "Select Model…"]
            ),
            (
                .paused(.speechAssetMissing(localeIdentifier: "ja_JP")),
                .text,
                "Paused: Speech Pack Needed",
                "On-Device Speech Pack Required (ja_JP)",
                ["Install Speech Pack", "Switch to Text (⌘D)"]
            ),
            (
                .paused(.targetAmbiguousOrStalled),
                .text,
                "Paused: Needs Guidance",
                "Target Ambiguous or Unchanged After Retry",
                ["Resume", "Select Model…", "Stop"]
            ),
            (.stopped, .text, "Stopped", nil, ["Composer", "Voice Mode (⌘D)", "Model"])
        ]

        for (state, modality, expectedPill, expectedBanner, expectedControls) in expectedRows {
            let presentation = SessionStatePresentation.resolve(for: state, modality: modality)
            XCTAssertEqual(presentation.hudPill, expectedPill)
            XCTAssertEqual(presentation.inlineBannerTitle, expectedBanner)
            XCTAssertEqual(presentation.controlLabels, expectedControls)

            uiStore.sessionState = state
            uiStore.inputModality = modality
            hudRoot.layoutSubtreeIfNeeded()
            let axNodes = collectAXNodes(in: hudRoot)
            XCTAssertEqual(axNodes[HUDBannerAccessibilityID.statePill]?.effectiveText, expectedPill)
            if let expectedBanner {
                XCTAssertEqual(axNodes[HUDBannerAccessibilityID.bannerTitle]?.effectiveText, expectedBanner)
                for control in presentation.controls where control != .composer {
                    let actionID = HUDBannerAccessibilityID.actionIdentifier(for: control)
                    XCTAssertEqual(
                        axNodes[actionID]?.effectiveText,
                        control.label,
                        "Expected AX button '\(actionID)' with exact §6.2 label '\(control.label)'"
                    )
                }
            }
        }

        // Resync uiStore back to real actor state before exercising all 10 live HUD banner action routes.
        await uiStore.syncFromCoordinator()

        // Route 1 & Route 5: `[ Re-check Readiness ]` and `[ Select Model… ]` on `.modelNotReady`
        fmDriver.setAvailability(.failure(.modelNotReady))
        await coordinator.handleInlineControl(.recheckReadiness)
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.modelNotReady)))

        try pressAXButton(withID: HUDBannerAccessibilityID.selectModel, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertTrue(settingsController.settingsWindow.isVisible)
        XCTAssertEqual(settingsController.selectedTab, .modelsAndAccounts)
        XCTAssertNil(NSApp?.modalWindow)
        settingsController.closeSettings()

        fmDriver.setAvailability(.success(4_096))
        try pressAXButton(withID: HUDBannerAccessibilityID.recheckReadiness, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .idle)

        // Route 4: `[ Open System Settings ]` on `.appleIntelligenceNotEnabled`
        permissions.clearOpenedTargets()
        fmDriver.setAvailability(.failure(.appleIntelligenceNotEnabled))
        await coordinator.handleInlineControl(.recheckReadiness)
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelUnavailable(.appleIntelligenceNotEnabled)))

        try pressAXButton(withID: HUDBannerAccessibilityID.openSystemSettings, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertEqual(permissions.openedTargets(), [.appleIntelligence])
        fmDriver.setAvailability(.success(4_096))
        await coordinator.handleInlineControl(.recheckReadiness)
        await uiStore.syncFromCoordinator()

        // Route 3: `[ Open Privacy Settings ]` on `.permissionRevoked(.accessibility)`
        permissions.clearOpenedTargets()
        permissions.setGranted(false, for: .accessibility)
        await coordinator.submitUserText("Step 1 を確認")
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.permissionRevoked(.accessibility)))

        try pressAXButton(withID: HUDBannerAccessibilityID.openPrivacySettings, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertEqual(permissions.openedTargets(), [.permission(.accessibility)])
        permissions.setGranted(true, for: .accessibility)
        try pressAXButton(withID: HUDBannerAccessibilityID.resume, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .idle)

        // Route 6 & Route 7: `[ Install Speech Pack ]` (honest M1 fail-closed) and `[ Switch to Text (⌘D) ]`
        installedLocalesLock.withLock { $0 = ["en_US"] }
        await coordinator.toggleInputModality()
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))

        try pressAXButton(withID: HUDBannerAccessibilityID.installSpeechPack, in: hudRoot)
        await uiStore.flushCommands()
        // Honest M1 fail-closed: remains paused in `.speechAssetMissing("ja_JP")` with zero modal dialogs.
        XCTAssertEqual(uiStore.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))
        XCTAssertNil(NSApp?.modalWindow)

        try pressAXButton(withID: HUDBannerAccessibilityID.switchToTextCmdD, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.inputModality, .text)
        XCTAssertEqual(uiStore.sessionState, .idle)
        installedLocalesLock.withLock { $0 = ["ja_JP", "en_US"] }

        // Route 9: `[ Resume Task Only (Muted) ]` on `.quotaOrRateLimited`
        await coordinator.toggleInputModality()
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .listening)
        await coordinator.handleQuotaOrRateLimited(retryAfterSeconds: 15)
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.quotaOrRateLimited))

        try pressAXButton(withID: HUDBannerAccessibilityID.resumeTaskOnlyMuted, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.inputModality, .voice)
        XCTAssertEqual(uiStore.sessionState, .muted, "Resume Task Only (Muted) must never re-enter .listening")
        await coordinator.switchToTextModality()
        await uiStore.syncFromCoordinator()

        // Route 2: `[ Sign In / Update Key… ]` on `.authRequired`
        let authEndpoint = EndpointConfiguration(
            displayName: "Auth Test Endpoint",
            preset: .openAICompatibleCustom,
            baseURLString: "https://auth.example.test/v1",
            modelIdentifier: "auth-mini"
        )
        uiStore.upsertEndpointConfiguration(authEndpoint, apiKey: nil)
        await uiStore.flushCommands()
        let unauthedBackend = OpenAICompatibleBackend(
            configuration: authEndpoint,
            apiKeyProvider: { nil },
            requiresAPIKey: true
        )
        await coordinator.setModelBackend(unauthedBackend)
        await coordinator.handleInlineControl(.recheckReadiness)
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.authRequired))

        try pressAXButton(withID: HUDBannerAccessibilityID.signInOrUpdateKey, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertTrue(settingsController.settingsWindow.isVisible)
        XCTAssertEqual(settingsController.selectedTab, .modelsAndAccounts)
        XCTAssertEqual(
            settingsController.viewState.modelPickerDraftState.expandedEditorEndpointID,
            authEndpoint.id
        )
        settingsController.closeSettings()

        // Route 8 & Route 10: `[ Resume ]` (fresh re-observe on `.modelChanged`) and `[ Stop ]`
        let preResumeEpochs = await perception.capturedEpochs.count
        await coordinator.setModelBackend(AppleFMBackend(driver: fmDriver))
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.modelChanged))

        try pressAXButton(withID: HUDBannerAccessibilityID.resume, in: hudRoot)
        await uiStore.flushCommands()
        let postResumeEpochs = await perception.capturedEpochs.count
        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertEqual(postResumeEpochs, preResumeEpochs + 1, "[ Resume ] after model switch must capture a fresh ObservationSnapshot")

        // Trigger `.manualTakeover` and exercise inline `[ Stop ]` (`hud.banner.action.stop`).
        let clickDecision = StepDecision(
            mode: .act,
            replyText: "Step 1 をクリックします。",
            action: ActionSpec(target: .candidateID("#e1"), kind: .click)
        )
        let actingDriver = MutableAppleFMDriver(initialAvailability: .success(4_096), decision: clickDecision)
        await coordinator.setModelBackend(AppleFMBackend(driver: actingDriver))
        await coordinator.resumeSession()
        await motor.setSuspendDuringExecute(true)
        let actingTask = Task {
            await coordinator.submitUserText("Step 1 をクリック")
        }
        await motor.waitForExecuteStart()
        _ = abortController.emitAbort(branch: .nonSkydiveTakeover)
        await motor.releaseSuspendedExecute()
        await actingTask.value
        await motor.setSuspendDuringExecute(false)
        await uiStore.syncFromCoordinator()
        XCTAssertEqual(uiStore.sessionState, .paused(.manualTakeover))

        try pressAXButton(withID: HUDBannerAccessibilityID.stop, in: hudRoot)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .stopped)
        XCTAssertTrue(hudPanel.isVisible, "Inline [ Stop ] enters .stopped while leaving SkydiveHUDPanel open")
        XCTAssertNil(NSApp?.modalWindow)
    }

    // MARK: - 5. Credential Isolation, Zero opencode serve / opencode.db & Quartz Geometry Static Audit

    func testZeroCredentialStoreReadsZeroOpenCodeServeZeroOpenCodeDBAndMainDisplayQuartzGeometry() throws {
        let repoRoot = try locateRepositoryRoot()
        let sourcesRoot = repoRoot.appendingPathComponent("Sources", isDirectory: true).standardizedFileURL

        let forbiddenStringFragments: [String] = [
            ["~/", ".co", "dex"].joined(),
            ["codex-runtime-home", "/auth.json"].joined(),
            ["~/", ".cla", "ude"].joined(),
            ["~/", ".her", "mes"].joined(),
            [".local/share/", "opencode"].joined(),
            ["opencode", ".db"].joined(),
            ["opencode", " serve"].joined()
        ]
        let forbiddenNSScreenMainToken = ["NSScreen", ".main"].joined()
        let ownSurfacePublisherPaths: Set<String> = [
            "SkydiveApp/AppEnvironment.swift",
            "SkydiveApp/SkydiveAppDelegate.swift",
            "SkydiveUI/HUD/SkydiveHUDPanel.swift",
            "SkydiveUI/Onboarding/OnboardingWindowController.swift",
            "SkydiveUI/Settings/SkydiveSettingsWindowController.swift"
        ]

        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: sourcesRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        )
        let prefix = sourcesRoot.path.hasSuffix("/") ? sourcesRoot.path : "\(sourcesRoot.path)/"
        var scannedCount = 0
        var inspectedOwnSurfacePublishers = 0

        for case let fileURL as URL in enumerator {
            let standardized = fileURL.standardizedFileURL
            guard standardized.pathExtension == "swift",
                  standardized.path.hasPrefix(prefix) else {
                continue
            }
            let relative = String(standardized.path.dropFirst(prefix.count))
            if relative == "SkydiveProbe" || relative.hasPrefix("SkydiveProbe/") {
                continue
            }

            let source = try String(contentsOf: standardized, encoding: .utf8)
            let partitioned = SmokeSourcePartitioner.partition(source)
            scannedCount += 1

            for literal in partitioned.stringLiterals {
                let lower = literal.lowercased()
                for forbidden in forbiddenStringFragments {
                    XCTAssertFalse(
                        lower.contains(forbidden.lowercased()),
                        "Forbidden credential/daemon reference '\(forbidden)' found in Sources/\(relative)"
                    )
                }
            }

            if ownSurfacePublisherPaths.contains(relative) {
                inspectedOwnSurfacePublishers += 1
                XCTAssertFalse(
                    partitioned.codeOnly.contains(forbiddenNSScreenMainToken),
                    "OwnSurfaceSnapshot publisher Sources/\(relative) must use CGDisplayBounds(CGMainDisplayID()).height, never \(forbiddenNSScreenMainToken)"
                )
            }
        }

        XCTAssertGreaterThanOrEqual(scannedCount, 25)
        XCTAssertEqual(inspectedOwnSurfacePublishers, ownSurfacePublisherPaths.count)
    }

    // MARK: - 6. Opt-In Live OpenCode [ Test Connection & Capabilities ] Round-Trip (SKYDIVE_LIVE_GATE_*)

    @MainActor
    func testOptInLiveOpenCodeTestConnectionAndCapabilitiesSmokeGate() async throws {
        let env = ProcessInfo.processInfo.environment
        let explicitLiveFlag = (env["SKYDIVE_RUN_LIVE_M1B_SMOKE"] == "1")
            || (env["SKYDIVE_RUN_LIVE_SMOKE_GATE"] == "1")
            || (env["SKYDIVE_RUN_LIVE_GATE"] == "1")
        let disableLiveFlag = (env["SKYDIVE_DISABLE_LIVE_SMOKE"] == "1")
        let hasBaseURLEnv = !(env[LiveTextClickGateConfiguration.envBaseURL]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty ?? true)
        let hasModelIDEnv = !(env[LiveTextClickGateConfiguration.envModelID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty ?? true)

        if disableLiveFlag && !explicitLiveFlag {
            throw XCTSkip("LIVE_SMOKE_DISABLED: SKYDIVE_DISABLE_LIVE_SMOKE=1 set.")
        }

        if !explicitLiveFlag && !hasBaseURLEnv && !hasModelIDEnv {
            throw XCTSkip(
                "LIVE_SMOKE_NOT_EXECUTED (opt-in only): set SKYDIVE_LIVE_GATE_BASE_URL and SKYDIVE_LIVE_GATE_MODEL_ID (plus optional SKYDIVE_LIVE_GATE_API_KEY and SKYDIVE_LIVE_GATE_API_STYLE, or SKYDIVE_RUN_LIVE_M1B_SMOKE=1) to execute the live OpenCode [ Test Connection & Capabilities ] smoke gate."
            )
        }

        // Once opted in (either via SKYDIVE_RUN_LIVE_* or operator SKYDIVE_LIVE_GATE_*), never skip silently:
        // missing required variables or prohibited LM Studio targets fail closed immediately.
        let gateConfig = try LiveTextClickGateConfiguration.parse(environment: env)
        let secretsToRedact = gateConfig.apiKey.map { [$0] } ?? []

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let configURL = try workspace.fileURL("Skydive/provider-configuration.json")
        let jsonlOutputURL: URL
        if let explicitJSONL = env["SKYDIVE_LIVE_M1B_SMOKE_JSONL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitJSONL.isEmpty {
            jsonlOutputURL = URL(fileURLWithPath: explicitJSONL, isDirectory: false).standardizedFileURL
        } else {
            jsonlOutputURL = try workspace.fileURL("m1b-live-smoke.jsonl")
        }

        let availability = UnavailableAppleFMAvailability(reason: .modelNotReady)
        var endpointToPersist = gateConfig.endpointConfiguration
        endpointToPersist.displayName = "OpenCode Live Smoke"

        // Step 1: Launch 1 verifies first-launch `modelNotReady` fail-closed, then persists OpenCode endpoint.
        do {
            let store1 = ProviderConfigurationStore(fileURL: configURL)
            let secretStore1 = KeychainSecretStore()
            let classifier1 = OllamaLocalityClassifier()
            let prober1 = ConnectionCapabilityProber(
                secretStore: secretStore1,
                ollamaClassifier: classifier1,
                requestTimeoutSeconds: 25.0
            )
            let builder1 = LiveModelBackendBuilder(
                secretStore: secretStore1,
                ollamaClassifier: classifier1,
                availabilityProvider: availability
            )
            let coordinator1 = SessionCoordinator(
                configurationStore: store1,
                backendBuilder: builder1,
                perception: SmokeGatePerceptionStub(),
                motorExecutor: SmokeGateMotorStub(),
                permissionChecker: ConfigurableSmokePermissionChecker(),
                ollamaClassifier: classifier1,
                capabilityProber: prober1,
                availabilityProvider: availability
            )
            let uiStore1 = SessionUIStore(coordinator: coordinator1)
            uiStore1.handleInlineControl(.recheckReadiness)
            await uiStore1.flushCommands()
            XCTAssertEqual(uiStore1.sessionState, .paused(.modelUnavailable(.modelNotReady)))

            uiStore1.upsertEndpointConfiguration(endpointToPersist, apiKey: gateConfig.apiKey)
            uiStore1.selectModel(.configuredEndpoint(endpointID: endpointToPersist.id))
            await uiStore1.flushCommands()

            let rawDiskJSON = try String(contentsOf: configURL, encoding: .utf8)
            if let secret = gateConfig.apiKey, !secret.isEmpty {
                XCTAssertFalse(rawDiskJSON.contains(secret), "API key must never be written to provider-configuration.json")
            }
        }

        // Step 2: Relaunch restores persisted endpoint selection and executes live `[ Test Connection & Capabilities ]`.
        let store2 = ProviderConfigurationStore(fileURL: configURL)
        let secretStore2 = KeychainSecretStore()
        let classifier2 = OllamaLocalityClassifier()
        let prober2 = ConnectionCapabilityProber(
            secretStore: secretStore2,
            ollamaClassifier: classifier2,
            requestTimeoutSeconds: 25.0
        )
        let builder2 = LiveModelBackendBuilder(
            secretStore: secretStore2,
            ollamaClassifier: classifier2,
            availabilityProvider: availability
        )
        let recorder = EvalJSONLRecorder(explicitFileURL: jsonlOutputURL, isEnabled: true)
        let coordinator2 = SessionCoordinator(
            configurationStore: store2,
            backendBuilder: builder2,
            perception: SmokeGatePerceptionStub(),
            motorExecutor: SmokeGateMotorStub(),
            permissionChecker: ConfigurableSmokePermissionChecker(),
            ollamaClassifier: classifier2,
            capabilityProber: prober2,
            evalRecorder: recorder,
            availabilityProvider: availability
        )
        let uiStore2 = SessionUIStore(coordinator: coordinator2)
        await uiStore2.flushCommands()

        XCTAssertEqual(uiStore2.savedModelSelection, .configuredEndpoint(endpointID: endpointToPersist.id))
        if let apiKey = gateConfig.apiKey {
            uiStore2.upsertEndpointConfiguration(endpointToPersist, apiKey: apiKey)
            await uiStore2.flushCommands()
        }

        let pickerDescriptor = ModelPickerDescriptor.resolve(from: uiStore2)
        let row = try XCTUnwrap(
            pickerDescriptor.endpointRows.first { $0.id == endpointToPersist.id }
        )
        let interaction = ModelPickerInteractionController(
            coordinator: uiStore2,
            draftState: ModelPickerDraftState()
        )

        let signposts = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let probeStartTicks = MonotonicTime.nowTicks()
        let s5Token = signposts.beginStage(.s5)
        interaction.testConnectionAndCapabilities(row)
        await uiStore2.flushCommands()
        let s5DurationNs = signposts.endStage(s5Token)
        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: probeStartTicks, to: MonotonicTime.nowTicks()).rounded())

        let probeResult = try XCTUnwrap(
            uiStore2.latestConnectionProbeResults[endpointToPersist.id],
            "Expected live ConnectionProbeResult for persisted OpenCode endpoint"
        )
        let redactedError = OriginPinnedHTTPClient.redactCredentials(
            in: probeResult.errorDescription ?? "",
            secrets: secretsToRedact
        )

        XCTAssertTrue(
            probeResult.reachable,
            "Live OpenCode [ Test Connection & Capabilities ] failed (httpStatus=\(String(describing: probeResult.httpStatusCode)), error=\(redactedError))"
        )
        XCTAssertTrue((200...299).contains(probeResult.httpStatusCode ?? 0))
        XCTAssertNotNil(probeResult.detectedStructuredOutput)
        XCTAssertNotNil(probeResult.detectedAcceptsStillImages)
        XCTAssertNil(probeResult.errorDescription)

        let expectedPresentation = SessionStatePresentation.resolve(
            for: uiStore2.sessionState,
            modality: uiStore2.inputModality
        )
        let stateLabelExactMatch = (uiStore2.statePresentation.hudPill == expectedPresentation.hudPill)
            && (uiStore2.statePresentation.inlineBannerTitle == expectedPresentation.inlineBannerTitle)

        let networkProfile = LocalRuntimePresets.isLoopbackOrigin(gateConfig.canonicalOrigin)
            ? "loopback"
            : "directHTTPS"
        let record = EvalRunRecord(
            runID: "m1b-live-smoke-\(UUID().uuidString.lowercased())",
            taskID: "T8",
            trialIndex: 0,
            backendID: BackendID.openAICompatible(endpointID: endpointToPersist.id).identifierString,
            latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
            coldStart: true,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: uiStore2.actionSpeedProfile.rawValue,
            contextSize: nil,
            promptTokens: 0,
            customRuleCount: 0,
            imageAttached: probeResult.detectedAcceptsStillImages == true,
            imageDimsPx: (probeResult.detectedAcceptsStillImages == true)
                ? EvalImageDimsPx(width: 1, height: 1)
                : nil,
            stageTimestampsNs: StageTimestampsNs(s5Ns: s5DurationNs),
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: probeResult.reachable ? nil : max(1, elapsedMs),
            stateLabelExactMatch: stateLabelExactMatch,
            groundTruthPassed: probeResult.reachable && stateLabelExactMatch
        )
        try await recorder.record(record)

        let persistedRecords = try EvalJSONLRecorder.readRecords(from: jsonlOutputURL)
        XCTAssertEqual(persistedRecords.count, 1)
        XCTAssertEqual(persistedRecords.first?.groundTruthPassed, true)
        XCTAssertEqual(persistedRecords.first?.stateLabelExactMatch, true)

        let summaryLine = "M1bSmokeGateTests LIVE_PASS: origin=\(gateConfig.canonicalOrigin.originString) status=\(probeResult.httpStatusCode ?? 0) structured=\(probeResult.detectedStructuredOutput?.rawValue ?? "nil") vision=\(probeResult.detectedAcceptsStillImages == true) latencyMs=\(probeResult.latencyMs ?? elapsedMs)\n"
        FileHandle.standardOutput.write(Data(summaryLine.utf8))
    }

    // MARK: - Helpers

    @MainActor
    private func pressAXButton(withID identifier: String, in rootView: NSView) throws {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        rootView.needsLayout = true
        rootView.layoutSubtreeIfNeeded()
        let nodes = collectAXNodes(in: rootView)
        let target = try XCTUnwrap(
            nodes[identifier],
            "Expected live AX button with identifier '\(identifier)'"
        )
        XCTAssertTrue(
            target.element.accessibilityPerformPress(),
            "Expected accessibilityPerformPress() to succeed on '\(identifier)'"
        )
    }

    @MainActor
    private func collectAXNodes(in root: Any) -> [String: SmokeAXNode] {
        var table: [String: SmokeAXNode] = [:]
        var visited: Set<ObjectIdentifier> = []
        visitAXNode(root, visited: &visited, into: &table)
        return table
    }

    @MainActor
    private func visitAXNode(
        _ raw: Any,
        visited: inout Set<ObjectIdentifier>,
        into table: inout [String: SmokeAXNode]
    ) {
        let objectID = ObjectIdentifier(raw as AnyObject)
        guard visited.insert(objectID).inserted else {
            return
        }
        guard let element = raw as? (any NSAccessibilityProtocol) else {
            return
        }

        if let identifier = element.accessibilityIdentifier(), !identifier.isEmpty {
            let role = element.accessibilityRole()
            let snapshot = SmokeAXNode(
                identifier: identifier,
                role: role,
                label: element.accessibilityLabel(),
                title: element.accessibilityTitle(),
                valueText: element.accessibilityValue() as? String,
                element: element
            )
            if let existing = table[identifier] {
                if existing.role != .button && snapshot.role == .button {
                    table[identifier] = snapshot
                } else if existing.effectiveText == nil && snapshot.effectiveText != nil {
                    table[identifier] = snapshot
                }
            } else {
                table[identifier] = snapshot
            }
        }

        if let children = element.accessibilityChildren() {
            for child in children {
                visitAXNode(child, visited: &visited, into: &table)
            }
        }
        if let contents = element.accessibilityContents() {
            for item in contents {
                visitAXNode(item, visited: &visited, into: &table)
            }
        }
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
            domain: "M1bSmokeGateTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate Skydive repository root"]
        )
    }
}
