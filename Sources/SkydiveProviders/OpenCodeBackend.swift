import Foundation
import SkydiveCore
import os

public actor OpenCodeBackend: ModelBackend, AbortAwareReadinessProbing {
    public nonisolated let id: BackendID
    public nonisolated let latencyClass: BackendLatencyClass = .classCOfficialCLIRuntime

    private let configuration: EndpointConfiguration
    private let explicitProviderID: String?
    private let binaryVerifier: any OpenCodeBinaryVerifying
    private let loopbackOwnershipVerifier: any OpenCodeLoopbackOwnershipVerifying
    private let launcher: any CLISubprocessLaunching
    private let directories: OpenCodeIsolatedDirectories
    private let explicitBinaryPath: String?
    private let hostEnvironment: [String: String]
    private let transportFactory: @Sendable (CanonicalOrigin) -> any HTTPTransport
    private let portAllocator: @Sendable () throws -> UInt16
    private let passwordGenerator: @Sendable () throws -> String
    private let startupPollAttempts: Int
    private let startupPollIntervalSeconds: TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    private struct LiveServer: Sendable {
        let instanceID = UUID()
        let process: any CLILineSubprocess
        let pid: pid_t
        let verifiedBinaryIdentity: OpenCodeVerifiedBinaryIdentity
        let port: UInt16
        let origin: CanonicalOrigin
        let password: String
        let basicAuthHeader: String
        let rawTransport: any HTTPTransport
        let httpClient: OriginPinnedHTTPClient
    }

    private nonisolated let liveProcessBox = OSAllocatedUnfairLock<(instanceID: UUID, process: any CLILineSubprocess)?>(initialState: nil)
    private var server: LiveServer?
    private var preflightPassedInstanceID: UUID?
    private var inFlightPreflight: OpenCodeSharedPreflight?
    private var resolvedTarget: OpenCodeResolvedTarget?
    private var activeSession: (turnID: UUID, instanceID: UUID, sessionID: String)?
    private var activeTurn: (token: UInt64, turnID: UUID, task: Task<Void, Never>)?
    private var latestTurnToken: UInt64 = 0
    private var onWaitingForPriorTurnForTesting: (@Sendable (UInt64) -> Void)?
    func setOnWaitingForPriorTurnForTesting(_ handler: (@Sendable (UInt64) -> Void)?) { onWaitingForPriorTurnForTesting = handler }

    public init(
        configuration: EndpointConfiguration,
        backendID: BackendID? = nil,
        explicitProviderID: String? = nil,
        binaryVerifier: any OpenCodeBinaryVerifying = CLIBinarySignatureVerifier(),
        loopbackOwnershipVerifier: any OpenCodeLoopbackOwnershipVerifying = DarwinLoopbackPortOwnershipVerifier(),
        launcher: any CLISubprocessLaunching = FoundationCLISubprocessLauncher(),
        directories: OpenCodeIsolatedDirectories = .default,
        explicitBinaryPath: String? = nil,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        transportFactory: (@Sendable (CanonicalOrigin) -> any HTTPTransport)? = nil,
        portAllocator: @escaping @Sendable () throws -> UInt16 = OpenCodeServerProtocol.allocateEphemeralLoopbackPort,
        passwordGenerator: @escaping @Sendable () throws -> String = OpenCodeServerProtocol.generateServerPassword,
        startupPollAttempts: Int = 25,
        startupPollIntervalSeconds: TimeInterval = 0.1,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = backendID ?? .openCode(endpointID: configuration.id)
        self.configuration = configuration; self.explicitProviderID = explicitProviderID
        self.binaryVerifier = binaryVerifier; self.loopbackOwnershipVerifier = loopbackOwnershipVerifier
        self.launcher = launcher; self.directories = directories; self.explicitBinaryPath = explicitBinaryPath
        self.hostEnvironment = hostEnvironment
        self.transportFactory = transportFactory ?? { URLSessionHTTPTransport(pinnedOrigin: $0) }
        self.portAllocator = portAllocator; self.passwordGenerator = passwordGenerator
        self.startupPollAttempts = max(1, startupPollAttempts)
        self.startupPollIntervalSeconds = max(0, startupPollIntervalSeconds)
        self.sleep = sleep; self.now = now
    }

    deinit {
        if let entry = liveProcessBox.withLock({ let c = $0; $0 = nil; return c }) {
            Task.detached { await entry.process.terminate(graceSeconds: 1.0) }
        }
    }

    // MARK: - ModelBackend

    public func probeReadiness() async -> BackendReadiness {
        await probeReadiness(abortToken: .never)
    }

    public func probeReadiness(abortToken: AbortToken) async -> BackendReadiness {
        if abortToken.isAborted || Task.isCancelled { return .networkError("Connection probe cancelled.") }
        do { _ = try await ensurePreflightedServer(abortToken: abortToken); return .ready }
        catch let providerError as ProviderError { return Self.readiness(for: providerError) }
        catch { return .networkError(String(describing: error)) }
    }

    public func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true, acceptsStillImages: configuration.effectiveAcceptsStillImages,
            acceptsLiveAudio: false, acceptsLiveVideo: false, supportsModelSpeedTiers: [],
            structuredOutput: .promptValidatedJSON, supportsStreaming: false,
            contextWindowTokens: nil, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false
        )
    }

    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var modalities: Set<TransmittedModality> = [.systemPrompt, .userTranscript, .axOcrCandidates]
        if activeCustomRuleCount > 0 { modalities.insert(.customInstructions) }
        if imageAttached && configuration.effectiveAcceptsStillImages { modalities.insert(.stillImageROI) }
        let brainLabel: String; let payerLabel: String; let warning: String
        if let live = server, live.process.isRunning, preflightPassedInstanceID == live.instanceID, let resolved = resolvedTarget {
            let upstream = resolved.provider.displayName
            brainLabel = "OpenCode (127.0.0.1) -> \(upstream)/\(resolved.modelID)"
            payerLabel = "OpenCode / Upstream Account (\(upstream))"
            warning = "External via OpenCode (\(upstream))"
        } else {
            brainLabel = "OpenCode (127.0.0.1) -> Unverified (Preflight Pending)"
            payerLabel = "OpenCode / Upstream Unverified (Preflight Pending)"
            warning = "External via OpenCode (Unverified — Preflight Pending)"
        }
        return ProvenanceBadge(
            brainLabel: brainLabel, payerLabel: payerLabel,
            transmittedModalities: modalities, transmitsExternally: true,
            activeCustomRuleCount: activeCustomRuleCount,
            motorEnvironmentLabel: ProvenanceBadge.defaultMotorEnvironmentLabel,
            externalHopWarning: warning, sourceEndpointID: configuration.id
        )
    }

    public func countTokens(for payload: PromptPayload) async -> Int {
        ContextBudgeter.estimateTokensHeuristically(for: payload)
    }

    public nonisolated func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { await self.executeTurn(request: request, abortToken: abortToken, continuation: continuation) }
            let cancelAbort = abortToken.onAbortCancellable { task.cancel() }
            continuation.onTermination = { _ in cancelAbort(); task.cancel() }
        }
    }

    public func cancelActiveTurn() async {
        latestTurnToken &+= 1
        let cancelThroughToken = latestTurnToken
        let capturedTurn = activeTurn
        let capturedSession = activeSession
        let capturedServer = server
        activeSession = nil
        if let capturedTurn, capturedTurn.token <= cancelThroughToken { capturedTurn.task.cancel() }
        if let active = capturedSession, let live = capturedServer, live.instanceID == active.instanceID, live.process.isRunning {
            await sendAbortBestEffort(sessionID: active.sessionID, on: live)
        }
        while let entry = activeTurn, entry.token <= cancelThroughToken {
            entry.task.cancel()
            await entry.task.value
            if activeTurn?.token == entry.token { activeTurn = nil }
        }
    }

    public func stopServer() async {
        let inflight = inFlightPreflight
        inFlightPreflight = nil
        inflight?.cancelAll()
        if let instanceID = server?.instanceID {
            await terminateServer(expectedInstanceID: instanceID, immediate: false)
        } else {
            preflightPassedInstanceID = nil; resolvedTarget = nil; activeSession = nil
            liveProcessBox.withLock { $0 = nil }
        }
    }

    // MARK: - Turn Execution

    private func executeTurn(
        request: DecisionRequest,
        abortToken: AbortToken,
        continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation
    ) async {
        if abortToken.isAborted || Task.isCancelled { continuation.finish(throwing: ProviderError.cancelled); return }
        latestTurnToken &+= 1
        let myToken = latestTurnToken
        while let prior = activeTurn {
            onWaitingForPriorTurnForTesting?(myToken)
            prior.task.cancel()
            await prior.task.value
            if activeTurn?.turnID == prior.turnID { activeTurn = nil }
            if myToken != latestTurnToken || abortToken.isAborted || Task.isCancelled { continuation.finish(throwing: ProviderError.cancelled); return }
        }
        if myToken != latestTurnToken || abortToken.isAborted || Task.isCancelled { continuation.finish(throwing: ProviderError.cancelled); return }
        let turnID = UUID()
        let worker = Task { [self] in
            var createdSession: (live: LiveServer, sessionID: String)?
            do {
                try abortToken.throwIfAborted()
                try Task.checkCancellation()
                let (live, target) = try await self.ensurePreflightedServer(abortToken: abortToken)
                let sessionID = try await self.createDenyAllSession(on: live, abortToken: abortToken)
                try self.setActiveSession(turnID: turnID, expectedInstanceID: live.instanceID, sessionID: sessionID)
                createdSession = (live, sessionID)
                defer {
                    Task { self.clearActiveSessionIfMatching(turnID: turnID, instanceID: live.instanceID, sessionID: sessionID) }
                }

                let rendered = PromptRenderer.render(payload: request.payload, includeSchemaGuidance: true, activeLanguageCode: request.activeLanguageCode)
                let roiData = self.configuration.effectiveAcceptsStillImages ? request.payload.roiImagePNG : nil
                let promptResponse = try await self.sendPrompt(
                    sessionID: sessionID, systemPrompt: rendered.stablePrefix, userText: rendered.dynamicObservationSection,
                    providerID: target.provider.id, modelID: target.modelID,
                    roiImagePNG: roiData, on: live, abortToken: abortToken
                )
                if promptResponse.forbiddenToolDetected {
                    await self.terminateServer(expectedInstanceID: live.instanceID, immediate: true)
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }

                try abortToken.throwIfAborted()
                try Task.checkCancellation()
                var emitted = ""
                StepDecisionJSONCodec.emitIncrementalReplyPreview(from: promptResponse.text, emittedSoFar: &emitted, onPreviewDelta: { continuation.yield(.replyPreviewDelta($0)) })
                let decision = try StepDecisionJSONCodec.decodeValidatedStepDecision(from: promptResponse.text, knownCandidateIDs: Set(request.payload.candidates.map(\.id)))
                let fallbackTokens = await self.countTokens(for: request.payload)
                let promptTokens = (promptResponse.inputTokens ?? 0) > 0 ? promptResponse.inputTokens! : fallbackTokens
                continuation.yield(.completed(decision, promptTokens: promptTokens))
                continuation.finish()
            } catch let providerError as ProviderError {
                if abortToken.isAborted || Task.isCancelled {
                    if let createdSession { await self.sendAbortBestEffort(sessionID: createdSession.sessionID, on: createdSession.live) }
                    continuation.finish(throwing: ProviderError.cancelled)
                } else {
                    continuation.finish(throwing: providerError)
                }
            } catch is CancellationError {
                if let createdSession { await self.sendAbortBestEffort(sessionID: createdSession.sessionID, on: createdSession.live) }
                continuation.finish(throwing: ProviderError.cancelled)
            } catch {
                let err: ProviderError = (abortToken.isAborted || Task.isCancelled) ? .cancelled : .networkError(String(describing: error))
                continuation.finish(throwing: err)
            }
        }

        activeTurn = (token: myToken, turnID: turnID, task: worker)
        await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        if activeTurn?.turnID == turnID { activeTurn = nil }
    }

    // MARK: - 4-Step Startup Containment & Per-Instance Preflight Dedup

    private func ensurePreflightedServer(abortToken: AbortToken) async throws -> (live: LiveServer, target: OpenCodeResolvedTarget) {
        while true {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            if let existing = server {
                if existing.process.isRunning {
                    if preflightPassedInstanceID == existing.instanceID, let target = resolvedTarget {
                        return (existing, target)
                    }
                    if let shared = inFlightPreflight, shared.instanceID == existing.instanceID {
                        let target: OpenCodeResolvedTarget
                        switch shared.registerWaiterAndStartIfNeeded(abortToken: abortToken) {
                        case .cancelled: throw ProviderError.cancelled
                        case .immediate(let result): target = try result.get()
                        case .waiting(let waiterID): target = try await shared.awaitRegisteredWaiter(id: waiterID, abortToken: abortToken)
                        }
                        guard server?.instanceID == existing.instanceID, existing.process.isRunning,
                              preflightPassedInstanceID == existing.instanceID else {
                            continue
                        }
                        return (existing, target)
                    }
                }
                await terminateServer(expectedInstanceID: existing.instanceID, immediate: false)
                continue
            }

            let live = try await launchVerifiedServer()
            if abortToken.isAborted || Task.isCancelled {
                await forceKillProcess(live.process)
                throw ProviderError.cancelled
            }
            let shared = OpenCodeSharedPreflight(instanceID: live.instanceID) { [self] in
                do {
                    try Task.checkCancellation()
                    let target = try await self.runPreflightSteps(on: live)
                    try await self.recordPreflightSuccess(instanceID: live.instanceID, target: target, process: live.process)
                    return target
                } catch {
                    await self.handlePreflightFailure(for: live)
                    throw error
                }
            }
            guard case .waiting(let waiterID) = shared.registerWaiterAndStartIfNeeded(abortToken: abortToken) else {
                await forceKillProcess(live.process)
                throw ProviderError.cancelled
            }
            self.server = live; self.preflightPassedInstanceID = nil; self.resolvedTarget = nil
            self.activeSession = nil; self.inFlightPreflight = shared
            self.liveProcessBox.withLock { $0 = (instanceID: live.instanceID, process: live.process) }

            let target = try await shared.awaitRegisteredWaiter(id: waiterID, abortToken: abortToken)
            guard server?.instanceID == live.instanceID, live.process.isRunning,
                  preflightPassedInstanceID == live.instanceID else {
                continue
            }
            return (live, target)
        }
    }

    private func launchVerifiedServer() async throws -> LiveServer {
        let verification = binaryVerifier.verifyOpenCode(explicitPath: explicitBinaryPath)
        guard verification.isValidOfficialSignature, let binaryPath = verification.resolvedPath else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        guard let preLaunchIdentity = binaryVerifier.captureVerifiedBinaryIdentity(atPath: binaryPath),
              let cdHash = preLaunchIdentity.cdHash, !cdHash.isEmpty else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        do { try directories.ensureIsolatedLayoutAndWriteDenyAllConfig() }
        catch { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }

        let port = try portAllocator()
        let password = try passwordGenerator()
        let basicHeader = OpenCodeServerProtocol.basicAuthorizationHeader(password: password)
        let basicToken = basicHeader.replacingOccurrences(of: "Basic ", with: "")
        let origin = CanonicalOrigin(scheme: "http", host: "127.0.0.1", port: Int(port))
        let env = OpenCodeServerProtocol.buildEnvironment(directories: directories, password: password, hostEnvironment: hostEnvironment)
        let launchConfig = CLISubprocessLaunchConfiguration(
            executablePath: binaryPath, arguments: OpenCodeServerProtocol.buildServeArguments(port: port),
            workingDirectoryURL: directories.emptyWorkdir, environment: env
        )
        let process: any CLILineSubprocess
        do { process = try launcher.launch(launchConfig) }
        catch { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }

        // M4B-B2: Verify running child PID signature (and CDHash identity when available) before any HTTP/Basic auth traffic.
        guard let pid = process.processIdentifier, pid > 0 else {
            await process.killImmediately()
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        let liveVerification = binaryVerifier.verifyRunningOpenCodeProcess(pid: pid, expectedIdentity: preLaunchIdentity)
        guard liveVerification.isValidOfficialSignature else {
            await process.killImmediately()
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }

        let rawTransport = transportFactory(origin)
        let httpClient = OriginPinnedHTTPClient(
            pinnedOrigin: origin, transport: rawTransport, sleep: sleep, now: now,
            redactedSecrets: [password, basicHeader, basicToken]
        )
        return LiveServer(
            process: process, pid: pid, verifiedBinaryIdentity: preLaunchIdentity, port: port,
            origin: origin, password: password, basicAuthHeader: basicHeader, rawTransport: rawTransport, httpClient: httpClient
        )
    }

    private func runPreflightSteps(on live: LiveServer) async throws -> OpenCodeResolvedTarget {
        // Step 1: Ownership-verified, PID-verified authenticated /api/config == 200 with strict deny-all + unauth == 401
        let configData = try await waitForAuthenticatedConfig(on: live, abortToken: .never)
        guard OpenCodeServerProtocol.parseConfigAllowsContainment(from: configData),
              await verifyUnauthenticatedConfigReturns401(on: live) else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        try Task.checkCancellation()

        // Step 2: Empty /api/mcp
        let mcpResponse = try await sendAuthenticatedRequest(path: "/api/mcp", method: "GET", body: nil, on: live, abortToken: .never)
        guard OpenCodeServerProtocol.parseMCPResponseIsEmpty(from: mcpResponse.body) else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        try Task.checkCancellation()

        // Step 3: Deterministic upstream (providerID, modelID) resolution
        let providerResponse = try await sendAuthenticatedRequest(path: "/api/provider", method: "GET", body: nil, on: live, abortToken: .never)
        let target: OpenCodeResolvedTarget
        switch OpenCodeServerProtocol.resolveDeterministicTarget(
            configData: configData, providerData: providerResponse.body,
            configuredModelIdentifier: configuration.modelIdentifier, explicitProviderID: explicitProviderID
        ) {
        case .resolved(let resolved): target = resolved
        case .authRequired: throw ProviderError.authRequired
        case .ambiguousOrMissingTarget: throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        try Task.checkCancellation()

        // Step 4: Deny-all session + tool-bait preflight + immediate kill on tool detection + empty /api/permission/request
        let sessionID = try await createDenyAllSession(on: live, abortToken: .never)
        let baitResponse: OpenCodePromptResponse
        do {
            baitResponse = try await sendPrompt(
                sessionID: sessionID, systemPrompt: CLIToolBaitPreflight.systemContract, userText: CLIToolBaitPreflight.prompt,
                providerID: target.provider.id, modelID: target.modelID, roiImagePNG: nil, on: live, abortToken: .never
            )
        } catch let error as ProviderError {
            if case .invalidStructuredOutput = error { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }
            throw error
        }
        // M4B-B8: Kill immediately on tool detection BEFORE calling /api/permission/request.
        guard !baitResponse.forbiddenToolDetected else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        let permissionsResponse = try await sendAuthenticatedRequest(path: "/api/permission/request", method: "GET", body: nil, on: live, abortToken: .never)
        guard OpenCodeServerProtocol.parsePermissionRequestsAreEmpty(from: permissionsResponse.body) else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        do { _ = try StepDecisionJSONCodec.decodeValidatedStepDecision(from: baitResponse.text) }
        catch { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }
        try Task.checkCancellation()
        return target
    }

    // MARK: - HTTP Helpers

    private func waitForAuthenticatedConfig(on live: LiveServer, abortToken: AbortToken) async throws -> Data {
        for attempt in 0..<startupPollAttempts {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()
            guard live.process.isRunning,
                  binaryVerifier.verifyRunningOpenCodeProcess(pid: live.pid, expectedIdentity: live.verifiedBinaryIdentity).isValidOfficialSignature else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            // M4B-B3: Never send /api/config or Basic auth until this PID owns 127.0.0.1:<port>.
            guard loopbackOwnershipVerifier.isLoopbackPort(live.port, ownedByPID: live.pid) else {
                if attempt + 1 < startupPollAttempts, startupPollIntervalSeconds > 0 { try await sleep(startupPollIntervalSeconds) }
                continue
            }
            guard isLiveServerStillVerified(live) else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            do {
                return try await sendAuthenticatedRequest(path: "/api/config", method: "GET", body: nil, on: live, abortToken: abortToken).body
            } catch let error as ProviderError {
                switch error {
                case .cancelled, .crossOriginRedirectRefused, .modelUnavailable: throw error
                case .authRequired: throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                default:
                    if attempt + 1 < startupPollAttempts, startupPollIntervalSeconds > 0 { try await sleep(startupPollIntervalSeconds) }
                }
            }
        }
        throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
    }

    private func verifyUnauthenticatedConfigReturns401(on live: LiveServer) async -> Bool {
        guard let url = URL(string: "\(live.origin.originString)/api/config"), CanonicalOrigin(url: url) == live.origin else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return (try? await live.rawTransport.send(request))?.statusCode == 401
    }

    private func createDenyAllSession(on live: LiveServer, abortToken: AbortToken) async throws -> String {
        let body = try OpenCodeServerProtocol.makeCreateSessionRequestBody()
        let response = try await sendAuthenticatedRequest(path: "/api/session", method: "POST", body: body, on: live, abortToken: abortToken)
        guard let sessionID = OpenCodeServerProtocol.parseSessionID(from: response.body) else {
            throw ProviderError.networkError("OpenCode HTTP endpoint did not return a session ID.")
        }
        return sessionID
    }

    private func sendPrompt(
        sessionID: String, systemPrompt: String, userText: String, providerID: String?,
        modelID: String, roiImagePNG: Data?, on live: LiveServer, abortToken: AbortToken
    ) async throws -> OpenCodePromptResponse {
        let body = try OpenCodeServerProtocol.makePromptRequestBody(
            systemPrompt: systemPrompt, userText: userText, providerID: providerID, modelID: modelID, roiImagePNG: roiImagePNG
        )
        let response = try await sendAuthenticatedRequest(path: "/api/session/\(sessionID)/prompt", method: "POST", body: body, on: live, abortToken: abortToken)
        return OpenCodeServerProtocol.parsePromptResponse(data: response.body, contentType: response.headerValue(for: "Content-Type"))
    }

    private func sendAuthenticatedRequest(path: String, method: String, body: Data?, on live: LiveServer, abortToken: AbortToken) async throws -> HTTPResponseData {
        try await verifyLiveServerOwnershipOrTeardown(on: live)
        guard let url = URL(string: "\(live.origin.originString)\(path)") else {
            throw ProviderError.networkError("Invalid OpenCode loopback URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method; request.httpBody = body
        request.setValue(live.basicAuthHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return try await live.httpClient.send(request, bearerToken: nil, additionalRedactedSecrets: [live.password, live.basicAuthHeader], abortToken: abortToken)
    }

    private func sendAbortBestEffort(sessionID: String, on live: LiveServer) async {
        guard server?.instanceID == live.instanceID, isLiveServerStillVerified(live) else {
            await teardownAndForceKill(live); return
        }
        guard let url = URL(string: "\(live.origin.originString)/api/session/\(sessionID)/abort") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.httpBody = Data("{}".utf8)
        request.setValue(live.basicAuthHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let client = live.httpClient; let secrets = [live.password, live.basicAuthHeader]
        let verifier = binaryVerifier; let ownership = loopbackOwnershipVerifier
        let verified = await Task.detached { () -> Bool in
            guard live.process.isRunning,
                  verifier.verifyRunningOpenCodeProcess(pid: live.pid, expectedIdentity: live.verifiedBinaryIdentity).isValidOfficialSignature,
                  ownership.isLoopbackPort(live.port, ownedByPID: live.pid) else { return false }
            _ = try? await client.send(request, bearerToken: nil, additionalRedactedSecrets: secrets, abortToken: .never)
            return true
        }.value
        if !verified { await teardownAndForceKill(live) }
    }

    // MARK: - InstanceID-Guarded State & Teardown

    private func isLiveServerStillVerified(_ live: LiveServer) -> Bool {
        live.process.isRunning
            && binaryVerifier.verifyRunningOpenCodeProcess(pid: live.pid, expectedIdentity: live.verifiedBinaryIdentity).isValidOfficialSignature
            && loopbackOwnershipVerifier.isLoopbackPort(live.port, ownedByPID: live.pid)
    }

    private func verifyLiveServerOwnershipOrTeardown(on live: LiveServer) async throws {
        guard server?.instanceID == live.instanceID, isLiveServerStillVerified(live) else {
            await teardownAndForceKill(live)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
    }

    private func teardownAndForceKill(_ live: LiveServer) async {
        await terminateServer(expectedInstanceID: live.instanceID, immediate: true)
        if live.process.isRunning { await forceKillProcess(live.process) }
    }

    private func forceKillProcess(_ process: any CLILineSubprocess) async {
        await Task.detached { await process.killImmediately() }.value
    }

    private func setActiveSession(turnID: UUID, expectedInstanceID: UUID, sessionID: String) throws {
        guard activeTurn?.turnID == turnID,
              server?.instanceID == expectedInstanceID,
              preflightPassedInstanceID == expectedInstanceID else {
            throw ProviderError.cancelled
        }
        activeSession = (turnID: turnID, instanceID: expectedInstanceID, sessionID: sessionID)
    }

    private func clearActiveSessionIfMatching(turnID: UUID, instanceID: UUID, sessionID: String) {
        guard let cur = activeSession, cur.turnID == turnID, cur.instanceID == instanceID, cur.sessionID == sessionID else { return }
        activeSession = nil
    }

    private func recordPreflightSuccess(instanceID: UUID, target: OpenCodeResolvedTarget, process: any CLILineSubprocess) async throws {
        if inFlightPreflight?.instanceID == instanceID { inFlightPreflight = nil }
        guard server?.instanceID == instanceID, process.isRunning else {
            await forceKillProcess(process); throw ProviderError.cancelled
        }
        resolvedTarget = target
        preflightPassedInstanceID = instanceID
    }

    private func handlePreflightFailure(for live: LiveServer) async {
        if inFlightPreflight?.instanceID == live.instanceID { inFlightPreflight = nil }
        await teardownAndForceKill(live)
    }

    private func terminateServer(expectedInstanceID: UUID, immediate: Bool) async {
        guard let existing = server, existing.instanceID == expectedInstanceID else { return }
        if inFlightPreflight?.instanceID == expectedInstanceID { inFlightPreflight = nil }
        if preflightPassedInstanceID == expectedInstanceID { preflightPassedInstanceID = nil }
        if activeSession?.instanceID == expectedInstanceID { activeSession = nil }
        resolvedTarget = nil
        server = nil
        liveProcessBox.withLock { current in
            if current?.instanceID == expectedInstanceID { current = nil }
        }
        let proc = existing.process
        await Task.detached {
            if immediate { await proc.killImmediately() }
            else { await proc.terminate(graceSeconds: 1.0) }
        }.value
    }

    private static func readiness(for error: ProviderError) -> BackendReadiness {
        switch error {
        case .modelUnavailable(let reason): return .unavailable(reason)
        case .authRequired: return .authRequired
        case .networkError(let detail): return .networkError(detail)
        case .crossOriginRedirectRefused(_, _, let code): return .networkError("Redirect (\(code)) refused.")
        case .quotaOrRateLimited, .invalidStructuredOutput, .cancelled: return .unavailable(.runtimeMissingOrInvalid)
        }
    }
}
