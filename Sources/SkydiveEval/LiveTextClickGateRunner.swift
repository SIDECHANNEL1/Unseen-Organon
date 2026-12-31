import AppKit
import ApplicationServices
import Foundation
import ObjectiveC
import SkydiveAudio
import SkydiveCore
import SkydiveMotor
import SkydiveOrchestrator
import SkydivePerception
import SkydiveProviders
import os

// MARK: - Operator Environment Configuration & LM Studio Prohibition Guard

public enum LiveTextClickGateError: Error, LocalizedError, Sendable, Equatable {
    case missingEnvironmentVariable(String)
    case invalidBaseURL(String)
    case invalidAPIStyle(String)
    case prohibitedLMStudioSubstitute(String)
    case accessibilityPermissionDenied
    case fixtureNotReady(String)
    case turnFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingEnvironmentVariable(let key):
            return "Missing required live-gate environment variable \(key)."
        case .invalidBaseURL(let reason):
            return "Invalid SKYDIVE_LIVE_GATE_BASE_URL: \(reason)"
        case .invalidAPIStyle(let raw):
            return "Invalid SKYDIVE_LIVE_GATE_API_STYLE '\(raw)' (expected 'responses' or 'chatCompletions')."
        case .prohibitedLMStudioSubstitute(let detail):
            return "LM Studio is prohibited as an Apple Foundation Models live-gate substitute (\(detail)). Supply OpenCode's low-cost OpenAI-compatible HTTP endpoint explicitly."
        case .accessibilityPermissionDenied:
            return "Accessibility TCC permission denied for Skydive.app (AXIsProcessTrusted() == false). Grant Accessibility in System Settings > Privacy & Security."
        case .fixtureNotReady(let detail):
            return "SkydiveGridFixture failed readiness check: \(detail)"
        case .turnFailed(let detail):
            return "Live text->click gate verification failed: \(detail)"
        }
    }
}

public struct LiveTextClickGateConfiguration: Sendable, Equatable {
    public static let envBaseURL = "SKYDIVE_LIVE_GATE_BASE_URL"
    public static let envModelID = "SKYDIVE_LIVE_GATE_MODEL_ID"
    public static let envAPIKey = "SKYDIVE_LIVE_GATE_API_KEY"
    public static let envAPIStyle = "SKYDIVE_LIVE_GATE_API_STYLE"

    public static let defaultPromptText = "Click the button titled \"Step 1\" in SkydiveGridFixture."
    public static let expectedTargetStepIndex = 1

    public var endpointConfiguration: EndpointConfiguration
    public var canonicalOrigin: CanonicalOrigin
    public var apiKey: String?

    public init(
        endpointConfiguration: EndpointConfiguration,
        canonicalOrigin: CanonicalOrigin,
        apiKey: String?
    ) {
        self.endpointConfiguration = endpointConfiguration
        self.canonicalOrigin = canonicalOrigin
        self.apiKey = apiKey
    }

    public static func parse(environment: [String: String]) throws -> LiveTextClickGateConfiguration {
        let rawSecret = environment[envAPIKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKey = (rawSecret?.isEmpty == false) ? rawSecret : nil
        let secretsToRedact = normalizedKey.map { [$0] } ?? []

        guard let rawBaseURL = environment[envBaseURL]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBaseURL.isEmpty else {
            throw LiveTextClickGateError.missingEnvironmentVariable(envBaseURL)
        }

        guard let rawModelID = environment[envModelID]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawModelID.isEmpty else {
            throw LiveTextClickGateError.missingEnvironmentVariable(envModelID)
        }

        guard let parsedOrigin = CanonicalOrigin(urlString: rawBaseURL),
              (parsedOrigin.scheme == "http" || parsedOrigin.scheme == "https") else {
            let safeURL = OriginPinnedHTTPClient.redactCredentials(in: rawBaseURL, secrets: secretsToRedact)
            throw LiveTextClickGateError.invalidBaseURL(safeURL)
        }

        // Enforce M1_DECISIONS.md #4: LM Studio is strictly barred as an Apple FM live-gate substitute.
        if isProhibitedLMStudioTarget(origin: parsedOrigin, baseURLString: rawBaseURL, modelID: rawModelID) {
            throw LiveTextClickGateError.prohibitedLMStudioSubstitute(parsedOrigin.originString)
        }

        let resolvedStyle: OpenAIAPIStyle
        if let rawStyle = environment[envAPIStyle]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawStyle.isEmpty {
            switch rawStyle.lowercased() {
            case "responses":
                resolvedStyle = .responses
            case "chatcompletions", "chat_completions", "chat-completions":
                resolvedStyle = .chatCompletions
            default:
                let safeStyle = OriginPinnedHTTPClient.redactCredentials(in: rawStyle, secrets: secretsToRedact)
                throw LiveTextClickGateError.invalidAPIStyle(safeStyle)
            }
        } else {
            resolvedStyle = .chatCompletions
        }

        let endpoint = EndpointConfiguration(
            displayName: "OpenCode Live Gate",
            preset: .openAICompatibleCustom,
            baseURLString: rawBaseURL,
            apiStyle: resolvedStyle,
            modelIdentifier: rawModelID,
            visionOverride: false,
            structuredJSONOverride: nil,
            externalRouteAcknowledged: true
        )

        return LiveTextClickGateConfiguration(
            endpointConfiguration: endpoint,
            canonicalOrigin: parsedOrigin,
            apiKey: normalizedKey
        )
    }

    private static func isProhibitedLMStudioTarget(
        origin: CanonicalOrigin,
        baseURLString: String,
        modelID: String
    ) -> Bool {
        let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        if loopbackHosts.contains(origin.host) && origin.port == 1_234 {
            return true
        }
        let lowerURL = baseURLString.lowercased()
        let lowerModel = modelID.lowercased()
        if lowerURL.contains("lmstudio") || lowerURL.contains("lm-studio") {
            return true
        }
        if lowerModel.contains("lmstudio") || lowerModel.contains("lm-studio") {
            return true
        }
        return false
    }
}

// MARK: - CLI Request & Exit Contracts

public struct LiveTextClickGateCLIRequest: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var gridFixtureExecutableURL: URL?
    public var environment: [String: String]

    public init(
        outputJSONLURL: URL,
        gridFixtureExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.outputJSONLURL = outputJSONLURL.standardizedFileURL
        self.gridFixtureExecutableURL = gridFixtureExecutableURL?.standardizedFileURL
        self.environment = environment
    }
}

public enum LiveTextClickGateExitOutcome: Sendable, Equatable {
    case passed(record: EvalRunRecord)
    case configurationOrTCCBlocked(message: String)
    case failed(message: String)

    public var exitCode: Int32 {
        switch self {
        case .passed:
            return 0
        case .configurationOrTCCBlocked:
            return 2
        case .failed:
            return 1
        }
    }
}

// MARK: - Opt-In Gate Non-Cooperative App Activation & Frontmost Keeper

/// Performs non-cooperative foreground activation strictly for the opt-in `--eval-live-click` fixture harness
/// on macOS 27 (where 0-argument cooperative `activate()` reverts focus to the prior active host app ~1.4 s into
/// an external HTTPS model call) without emitting SDK deprecation warnings.
public enum NonCooperativeAppActivator {
    /// `NSApplicationActivateAllWindows` (`1 << 0`).
    public static let activateAllWindowsBit: UInt = 1 << 0
    /// `NSApplicationActivateIgnoringOtherApps` (`1 << 1`).
    public static let activateIgnoringOtherAppsBit: UInt = 1 << 1
    /// Combined `[.activateAllWindows, .activateIgnoringOtherApps]` bitmask (`3`).
    public static let nonCooperativeRunningAppOptions: UInt = activateAllWindowsBit | activateIgnoringOtherAppsBit

    /// Invokes Objective-C `-[NSRunningApplication activateWithOptions:]` dynamically via its `IMP`
    /// so macOS 14+ cooperative-activation deprecations do not emit compiler warnings.
    @discardableResult
    public static func invokeActivateWithOptions(
        on target: NSObject,
        options: UInt = nonCooperativeRunningAppOptions
    ) -> Bool {
        let selector = NSSelectorFromString("activateWithOptions:")
        guard target.responds(to: selector) else {
            return false
        }
        let impOpt: IMP? = target.method(for: selector)
        guard let imp = impOpt else {
            return false
        }
        typealias ActivateWithOptionsIMP = @convention(c) (UnsafeMutableRawPointer, Selector, UInt) -> Bool
        let fn = unsafeBitCast(imp, to: ActivateWithOptionsIMP.self)
        return fn(Unmanaged.passUnretained(target).toOpaque(), selector, options)
    }

    /// Invokes Objective-C `-[NSApplication activateIgnoringOtherApps:]` dynamically via its `IMP`.
    @discardableResult
    public static func invokeActivateIgnoringOtherApps(
        on target: NSObject,
        ignoringOtherApps: Bool = true
    ) -> Bool {
        let selector = NSSelectorFromString("activateIgnoringOtherApps:")
        guard target.responds(to: selector) else {
            return false
        }
        let impOpt: IMP? = target.method(for: selector)
        guard let imp = impOpt else {
            return false
        }
        typealias ActivateIgnoringOtherAppsIMP = @convention(c) (UnsafeMutableRawPointer, Selector, Bool) -> Void
        let fn = unsafeBitCast(imp, to: ActivateIgnoringOtherAppsIMP.self)
        fn(Unmanaged.passUnretained(target).toOpaque(), selector, ignoringOtherApps)
        return true
    }

    /// Forces `app` frontmost using `activateWithOptions:` (`allWindows | ignoringOtherApps`) plus
    /// Accessibility TCC `kAXFrontmostAttribute` reinforcement when `AXIsProcessTrusted()` holds.
    @discardableResult
    public static func forceActivateRunningApplication(
        _ app: NSRunningApplication,
        pid: Int32,
        reinforceViaAXFrontmost: Bool = true
    ) -> Bool {
        guard !app.isTerminated else {
            return false
        }

        let selectorSupported = app.responds(to: NSSelectorFromString("activateWithOptions:"))
        let objcActivated: Bool
        if selectorSupported {
            objcActivated = invokeActivateWithOptions(on: app, options: nonCooperativeRunningAppOptions)
        } else {
            objcActivated = app.activate()
        }

        if reinforceViaAXFrontmost && pid > 0 && AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(axApp, 0.04)
            _ = AXUIElementSetAttributeValue(
                axApp,
                kAXFrontmostAttribute as CFString,
                NSNumber(value: true)
            )
        }

        if objcActivated || app.isActive {
            return true
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }
}

private struct UncheckedProcessRef: @unchecked Sendable {
    let process: Process

    init(_ process: Process) {
        self.process = process
    }
}

private struct UncheckedObserverTokens: @unchecked Sendable {
    let tokens: [NSObjectProtocol]

    init(_ tokens: [NSObjectProtocol]) {
        self.tokens = tokens
    }
}

/// Keeps `SkydiveGridFixture` frontmost across the ~1–3 s remote model call during `--eval-live-click`
/// when a host desktop app (such as `Helium`) regains foreground focus mid-turn.
///
/// Strictly scoped to the opt-in live-click harness, hard-bounded by `maxDurationSeconds`, and stopped
/// immediately when the turn finishes or the fixture process exits.
public final class FixtureFrontmostKeeper: Sendable {
    private struct State: Sendable {
        var pollTask: Task<Void, Never>?
        var workspaceObservers: UncheckedObserverTokens?
        var isStopped: Bool = false
        var activationCallCount: Int = 0
    }

    private let targetPID: Int32?
    private let pollIntervalNanoseconds: UInt64
    private let maxDurationNanoseconds: UInt64
    private let installWorkspaceObserver: Bool
    private let isFixtureAlive: @Sendable () -> Bool
    private let isFixtureFrontmost: @Sendable () -> Bool
    private let activateFixture: @Sendable () -> Bool

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    public init(
        targetPID: Int32? = nil,
        pollIntervalMilliseconds: UInt64 = 25,
        maxDurationSeconds: Double = 25.0,
        installWorkspaceObserver: Bool = false,
        isFixtureAlive: @escaping @Sendable () -> Bool,
        isFixtureFrontmost: @escaping @Sendable () -> Bool,
        activateFixture: @escaping @Sendable () -> Bool
    ) {
        self.targetPID = targetPID
        self.pollIntervalNanoseconds = max(5, pollIntervalMilliseconds) * 1_000_000
        let clampedSeconds = max(0.05, min(maxDurationSeconds, 120.0))
        self.maxDurationNanoseconds = UInt64((clampedSeconds * 1_000_000_000.0).rounded())
        self.installWorkspaceObserver = installWorkspaceObserver
        self.isFixtureAlive = isFixtureAlive
        self.isFixtureFrontmost = isFixtureFrontmost
        self.activateFixture = activateFixture
    }

    deinit {
        stopImmediate()
    }

    public static func live(
        fixturePID: Int32,
        fixtureProcess: Process,
        pollIntervalMilliseconds: UInt64 = 15,
        maxDurationSeconds: Double = 25.0
    ) -> FixtureFrontmostKeeper {
        let processRef = UncheckedProcessRef(fixtureProcess)
        return FixtureFrontmostKeeper(
            targetPID: fixturePID,
            pollIntervalMilliseconds: pollIntervalMilliseconds,
            maxDurationSeconds: maxDurationSeconds,
            installWorkspaceObserver: true,
            isFixtureAlive: {
                guard processRef.process.isRunning else {
                    return false
                }
                guard let app = NSRunningApplication(processIdentifier: fixturePID) else {
                    return false
                }
                return !app.isTerminated
            },
            isFixtureFrontmost: {
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let isActive = NSRunningApplication(processIdentifier: fixturePID)?.isActive ?? false
                return frontPID == fixturePID && isActive
            },
            activateFixture: {
                guard let app = NSRunningApplication(processIdentifier: fixturePID),
                      !app.isTerminated else {
                    return false
                }
                return NonCooperativeAppActivator.forceActivateRunningApplication(app, pid: fixturePID)
            }
        )
    }

    public var activationCount: Int {
        stateLock.withLock { $0.activationCallCount }
    }

    public var isRunning: Bool {
        stateLock.withLock { !$0.isStopped && $0.pollTask != nil }
    }

    @discardableResult
    public func reassertFrontmostIfNeeded() -> Bool {
        if stateLock.withLock({ $0.isStopped }) {
            return false
        }
        guard isFixtureAlive() else {
            stopImmediate()
            return false
        }
        if !isFixtureFrontmost() {
            _ = activateFixture()
            stateLock.withLock { state in
                if !state.isStopped {
                    state.activationCallCount += 1
                }
            }
        }
        return !stateLock.withLock({ $0.isStopped })
    }

    public func start() {
        let canStart: Bool = stateLock.withLock { state in
            !state.isStopped && state.pollTask == nil
        }
        guard canStart else {
            return
        }

        guard reassertFrontmostIfNeeded() else {
            return
        }

        let installedObservers: UncheckedObserverTokens?
        if installWorkspaceObserver {
            let expectedPID = targetPID
            let center = NSWorkspace.shared.notificationCenter
            let activateObserver = center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self else {
                    return
                }
                if let expectedPID,
                   let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   app.processIdentifier == expectedPID {
                    return
                }
                _ = self.reassertFrontmostIfNeeded()
            }
            let deactivateObserver = center.addObserver(
                forName: NSWorkspace.didDeactivateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self else {
                    return
                }
                if let expectedPID,
                   let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   app.processIdentifier != expectedPID {
                    return
                }
                _ = self.reassertFrontmostIfNeeded()
            }
            installedObservers = UncheckedObserverTokens([activateObserver, deactivateObserver])
        } else {
            installedObservers = nil
        }

        let pollNs = pollIntervalNanoseconds
        let maxNs = maxDurationNanoseconds
        let task = Task.detached(priority: .userInteractive) { [weak self] in
            let startTicks = MonotonicTime.nowTicks()
            let clock = ContinuousClock()
            while !Task.isCancelled {
                guard let self else {
                    break
                }
                if MonotonicTime.elapsedNanoseconds(from: startTicks, to: MonotonicTime.nowTicks()) >= maxNs {
                    self.stopImmediate()
                    break
                }
                if !self.reassertFrontmostIfNeeded() {
                    break
                }
                try? await clock.sleep(
                    for: .nanoseconds(Int64(clamping: pollNs)),
                    tolerance: .zero
                )
            }
            self?.stopImmediate()
        }

        let observersToCleanup: UncheckedObserverTokens? = stateLock.withLock { state in
            if state.isStopped || state.pollTask != nil {
                task.cancel()
                return installedObservers
            }
            state.pollTask = task
            state.workspaceObservers = installedObservers
            return nil
        }

        if let observersToCleanup {
            let center = NSWorkspace.shared.notificationCenter
            for token in observersToCleanup.tokens {
                center.removeObserver(token)
            }
        }
    }

    @discardableResult
    private func extractHandlesAndMarkStopped() -> Task<Void, Never>? {
        let extracted: (Task<Void, Never>?, UncheckedObserverTokens?) = stateLock.withLock { state in
            state.isStopped = true
            let task = state.pollTask
            let observers = state.workspaceObservers
            state.pollTask = nil
            state.workspaceObservers = nil
            return (task, observers)
        }
        if let observers = extracted.1 {
            let center = NSWorkspace.shared.notificationCenter
            for token in observers.tokens {
                center.removeObserver(token)
            }
        }
        extracted.0?.cancel()
        return extracted.0
    }

    public func stopImmediate() {
        _ = extractHandlesAndMarkStopped()
    }

    public func stop() async {
        if let task = extractHandlesAndMarkStopped() {
            _ = await task.value
        }
    }
}

// MARK: - Live & Seam-Testable Single-App Text -> Click Gate Runner (--eval-live-click)

private struct LiveGateFixtureReadyDTO: Decodable {
    var status: String
    var pid: Int32
}

@MainActor
public enum LiveTextClickGateRunner {
    /// Executes the opt-in M1a live gate inside packaged `Skydive.app --eval-live-click <jsonl>`
    /// using operator-supplied `SKYDIVE_LIVE_GATE_*` parameters through `OpenAICompatibleBackend`.
    public static func runLive(request: LiveTextClickGateCLIRequest) async -> LiveTextClickGateExitOutcome {
        let parsedConfig: LiveTextClickGateConfiguration
        do {
            parsedConfig = try LiveTextClickGateConfiguration.parse(environment: request.environment)
        } catch {
            return .configurationOrTCCBlocked(message: error.localizedDescription)
        }

        guard AXIsProcessTrusted() else {
            return .configurationOrTCCBlocked(
                message: LiveTextClickGateError.accessibilityPermissionDenied.localizedDescription
            )
        }

        let gridFixtureExec: URL
        do {
            gridFixtureExec = try EvalExecutableLocator.resolveGridFixtureExecutable(
                overrideURL: request.gridFixtureExecutableURL
            )
        } catch {
            return .configurationOrTCCBlocked(
                message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            )
        }

        let secretsToRedact = parsedConfig.apiKey.map { [$0] } ?? []
        // Prevent macOS App Nap / background XNU timer & IPC throttling while SkydiveGridFixture holds frontmost focus
        // during the multi-second OpenCode HTTPS turn before the < 5 ms pre-fire guard runs.
        let latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Skydive M1a live text-to-click turn and <5ms pre-fire AX guard"
        )
        defer {
            ProcessInfo.processInfo.endActivity(latencyActivity)
        }

        do {
            let workspace = try ScratchWorkspace()
            defer {
                try? workspace.cleanup()
            }

            let readyFileURL = try workspace.fileURL("grid-ready.json")
            let stateFileURL = try workspace.fileURL("grid-state.json")
            let eventsLogURL = try workspace.fileURL("grid-events.jsonl")

            let fixtureProcess = Process()
            fixtureProcess.executableURL = gridFixtureExec
            fixtureProcess.arguments = [
                "--scratch-dir", workspace.rootURL.path,
                "--ready-file", readyFileURL.path,
                "--state-file", stateFileURL.path,
                "--events-log", eventsLogURL.path,
                "--keep-frontmost",
                "--auto-quit-seconds", "25"
            ]
            fixtureProcess.standardOutput = FileHandle.nullDevice
            fixtureProcess.standardError = FileHandle.nullDevice
            try fixtureProcess.run()

            defer {
                EvalSubprocessRunner.forceKillImmediateSync(fixtureProcess)
            }

            let readyDTO = try await waitForFixtureReady(at: readyFileURL, timeoutSeconds: 3.5)
            let frontmostKeeper = FixtureFrontmostKeeper.live(
                fixturePID: readyDTO.pid,
                fixtureProcess: fixtureProcess,
                pollIntervalMilliseconds: 15,
                maxDurationSeconds: 25.0
            )
            frontmostKeeper.start()
            defer {
                frontmostKeeper.stopImmediate()
            }

            let axRegistry = AXElementRegistry()
            let snapshotter = AXSnapshotter(registry: axRegistry)
            let preflightStep1 = try await waitUntilFixtureFrontmostWithStep1(
                snapshotter: snapshotter,
                expectedPID: readyDTO.pid,
                timeoutSeconds: 2.5
            )

            let nonce = SyntheticEventNonce()
            let freezeGate = MotorFreezeGate()
            let abortController = AbortController(
                syntheticEventNonce: nonce,
                motorFreezeGate: freezeGate
            )
            try? abortController.start()
            defer {
                abortController.stop()
            }

            let actionExecutor = ActionExecutor(
                syntheticEventNonce: nonce,
                axPerformer: axRegistry,
                motorFreezeGate: freezeGate
            )
            // Pre-warm strict deadline timer, 2-attribute AX IPC, and scoped WindowServer z-order cache on the
            // already-observed readiness probe candidate before SessionCoordinator captures turn epoch 1.
            await actionExecutor.prewarmLivePreFirePath(probeCandidate: preflightStep1)

            let recorder = EvalJSONLRecorder(
                explicitFileURL: request.outputJSONLURL,
                isEnabled: true
            )

            let record = try await executePipelineAndVerify(
                configuration: parsedConfig,
                promptText: LiveTextClickGateConfiguration.defaultPromptText,
                httpTransport: nil,
                perception: snapshotter,
                motorExecutor: actionExecutor,
                abortController: abortController,
                permissionChecker: SystemPermissionChecker(),
                recorder: recorder,
                verifyTargetClick: {
                    // Stop the frontmost keeper as soon as the single turn finishes before terminating the fixture.
                    await frontmostKeeper.stop()
                    // Allow AppKit click handler in SkydiveGridFixture to flush grid-events.jsonl before SIGTERM.
                    try? await Task.sleep(for: .milliseconds(60))
                    _ = await EvalSubprocessRunner.terminateBounded(fixtureProcess, graceMilliseconds: 300)
                    let clicks = T4Runner.readFixtureClickRecords(at: eventsLogURL)
                    return clicks.contains { $0.stepIndex == LiveTextClickGateConfiguration.expectedTargetStepIndex }
                }
            )

            if record.groundTruthPassed {
                return .passed(record: record)
            } else {
                return .failed(
                    message: "Live text->click gate executed turn (\(record.runID)) without verified Step 1 fixture click (stateLabelExactMatch=\(record.stateLabelExactMatch), promptTokens=\(record.promptTokens))."
                )
            }
        } catch {
            let redacted = OriginPinnedHTTPClient.redactCredentials(
                in: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription),
                secrets: secretsToRedact
            )
            return .failed(message: redacted)
        }
    }

    /// Deterministic offline test seam running the real `OpenAICompatibleBackend` + `ContextBudgeter`
    /// + `SessionCoordinator` + `SessionUIStore` + `EvalJSONLRecorder` pipeline without live network or TCC.
    public static func executePipelineAndVerify(
        configuration: LiveTextClickGateConfiguration,
        promptText: String = LiveTextClickGateConfiguration.defaultPromptText,
        httpTransport: (any HTTPTransport)?,
        perception: any PerceptionCapturing,
        motorExecutor: any MotorExecuting,
        abortController: any AbortControlling,
        permissionChecker: any PermissionChecking,
        recorder: any EvalRecording,
        runID: String = "m1a-live-click-\(UUID().uuidString.lowercased())",
        verifyTargetClick: () async -> Bool
    ) async throws -> EvalRunRecord {
        let keyValue = configuration.apiKey
        let backend = OpenAICompatibleBackend(
            configuration: configuration.endpointConfiguration,
            transport: httpTransport,
            apiKeyProvider: { keyValue },
            requiresAPIKey: keyValue != nil
        )

        let coordinator = SessionCoordinator(
            perception: perception,
            contextBudgeter: ContextBudgeter(),
            backend: backend,
            motorExecutor: motorExecutor,
            abortController: abortController,
            permissionChecker: permissionChecker,
            speechAssets: SpeechReadinessProbe(
                supportedLocalesReader: { ["ja_JP", "en_US"] },
                installedLocalesReader: { ["ja_JP", "en_US"] }
            ),
            audioController: NoOpAudioSessionController()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)

        let signposts = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let turnStartTicks = MonotonicTime.nowTicks()
        let s5Token = signposts.beginStage(.s5)

        let submitTask = Task(priority: .userInteractive) {
            await coordinator.submitUserText(promptText)
        }
        await submitTask.value
        let totalTurnNs = signposts.endStage(s5Token)
        await uiStore.syncFromCoordinator()

        let finalState = await coordinator.currentState()
        let inspectorEntries = await coordinator.currentTurnInspectorEntries()
        let lateDeltasExecuted = await coordinator.lateStreamDeltasExecuted()
        let clickedTarget = await verifyTargetClick()

        let expectedIdlePresentation = SessionStatePresentation.resolve(for: .idle, modality: .text)
        let stateLabelExactMatch = (finalState == .idle)
            && (uiStore.statePresentation.hudPill == expectedIdlePresentation.hudPill)
            && (uiStore.statePresentation.inlineBannerTitle == expectedIdlePresentation.inlineBannerTitle)

        let candidateTablePopulated = inspectorEntries.last.map { !$0.candidateRowsSent.isEmpty } ?? false
        let promptTokens = inspectorEntries.last?.promptTokens ?? 0
        let groundTruthPassed = (finalState == .idle)
            && candidateTablePopulated
            && clickedTarget
            && stateLabelExactMatch
            && (lateDeltasExecuted == 0)

        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: turnStartTicks, to: MonotonicTime.nowTicks()).rounded())
        let networkProfile = configuration.canonicalOrigin.host == "127.0.0.1" || configuration.canonicalOrigin.host == "localhost"
            ? "loopback"
            : "directHTTPS"

        let record = EvalRunRecord(
            runID: runID,
            taskID: "T1",
            trialIndex: 0,
            backendID: backend.id.identifierString,
            latencyClass: backend.latencyClass.rawValue,
            coldStart: true,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
            contextSize: nil,
            promptTokens: promptTokens,
            customRuleCount: 0,
            imageAttached: false,
            imageDimsPx: nil,
            stageTimestampsNs: StageTimestampsNs(s5Ns: totalTurnNs),
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: lateDeltasExecuted,
            interventionCount: 0,
            timeToFailureMs: groundTruthPassed ? nil : max(1, elapsedMs),
            stateLabelExactMatch: stateLabelExactMatch,
            groundTruthPassed: groundTruthPassed
        )

        try await recorder.record(record)
        return record
    }

    // MARK: - Private Readiness Helpers

    private static func waitForFixtureReady(
        at readyFileURL: URL,
        timeoutSeconds: Double
    ) async throws -> LiveGateFixtureReadyDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyFileURL.path),
               let data = try? Data(contentsOf: readyFileURL),
               let dto = try? JSONDecoder().decode(LiveGateFixtureReadyDTO.self, from: data),
               dto.status == "ready" {
                return dto
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        throw LiveTextClickGateError.fixtureNotReady("Timed out waiting for grid-ready.json")
    }

    private static func waitUntilFixtureFrontmostWithStep1(
        snapshotter: AXSnapshotter,
        expectedPID: Int32,
        timeoutSeconds: Double
    ) async throws -> CandidateElement {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        var probeEpoch: UInt64 = 900_000
        while ContinuousClock.now < deadline {
            if let app = NSRunningApplication(processIdentifier: expectedPID),
               (!app.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != expectedPID) {
                _ = NonCooperativeAppActivator.forceActivateRunningApplication(app, pid: expectedPID)
            }
            probeEpoch &+= 1
            let snap = await snapshotter.captureSnapshot(epoch: probeEpoch)
            if snap.frontmostPID == expectedPID,
               let step1 = snap.candidates.first(where: { $0.title == "Step 1" }) {
                return step1
            }
            try? await Task.sleep(for: .milliseconds(35))
        }
        throw LiveTextClickGateError.fixtureNotReady(
            "AXSnapshotter could not observe frontmost SkydiveGridFixture buttons (verify Accessibility TCC grant)"
        )
    }
}
