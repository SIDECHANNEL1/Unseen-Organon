import Foundation
import os
import SkydiveCore

public actor CodexAppServerBackend: ModelBackend {
    public nonisolated let id: BackendID
    public nonisolated let latencyClass: BackendLatencyClass = .classCOfficialCLIRuntime

    private let configuration: EndpointConfiguration
    private let binaryVerifier: any CLIBinaryVerifying
    private let launcher: any CLISubprocessLaunching
    private let directories: CLIIsolatedRuntimeDirectories
    private let scratchManager: EphemeralROIScratchManager
    private let explicitBinaryPath: String?
    private let hostEnvironment: [String: String]
    private let sessionRegistry: CLIRuntimeSessionRegistry
    private let registryToken = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private let now: @Sendable () -> Date

    private final class LiveSession {
        let instanceID = UUID()
        let process: any CLILineSubprocess
        let workdirHandle: EphemeralEmptyWorkdirHandle
        var nextRequestID: Int = 1

        init(process: any CLILineSubprocess, workdirHandle: EphemeralEmptyWorkdirHandle) {
            self.process = process
            self.workdirHandle = workdirHandle
        }

        func allocateID() -> Int {
            let id = nextRequestID
            nextRequestID += 1
            return id
        }
    }

    private var session: LiveSession?
    private var connectingSessions: [UUID: LiveSession] = [:]
    private var invalidationGeneration: UInt64 = 0
    private var isPreflighting = false
    private var preflightWaiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []
    private var preflightPassedInstanceID: UUID?
    private struct CachedPendingQuotaError: Error { let error: ProviderError }
    private var activeTurnTask: Task<Void, Never>?
    private var activeTurnContext: (threadID: String, turnID: String)?
    private var activeROIHandle: EphemeralROIScratchHandle?
    private var pendingQuotaError: (error: ProviderError, expiresAt: Date?)?
    internal private(set) var turnWaiterCountForTesting = 0

    public init(configuration: EndpointConfiguration, binaryVerifier: any CLIBinaryVerifying = CLIBinarySignatureVerifier(), launcher: any CLISubprocessLaunching = FoundationCLISubprocessLauncher(), directories: CLIIsolatedRuntimeDirectories = .default, explicitBinaryPath: String? = nil, hostEnvironment: [String: String] = ProcessInfo.processInfo.environment, sessionRegistry: CLIRuntimeSessionRegistry = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.id = .codexCLI(endpointID: configuration.id)
        self.configuration = configuration
        self.binaryVerifier = binaryVerifier
        self.launcher = launcher
        self.directories = directories
        self.scratchManager = EphemeralROIScratchManager(directories: directories)
        self.explicitBinaryPath = explicitBinaryPath
        self.hostEnvironment = hostEnvironment
        self.sessionRegistry = sessionRegistry
        self.now = now
        let token = sessionRegistry.register(kind: .codexCLI) { [weak self] in
            await self?.invalidateSession()
        }
        registryToken.withLock { $0 = token }
    }

    deinit {
        if let token = registryToken.withLock({ let t = $0; $0 = nil; return t }) {
            sessionRegistry.unregister(token: token)
        }
    }

    private var modelDisplay: String {
        let trimmed = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (EndpointPreset.codexCLI.defaultModelIdentifier ?? "gpt-5.4") : trimmed
    }

    public func invalidateSession() async {
        invalidationGeneration &+= 1
        pendingQuotaError = nil
        let pending = Array(connectingSessions.values); connectingSessions.removeAll()
        let existing = session; await terminateAndClearSession()
        for live in pending where live !== existing { await terminateLiveSession(live) }
    }
    private func recordQuotaError(_ error: ProviderError) {
        if case .quotaOrRateLimited(let retry) = error {
            pendingQuotaError = (error: error, expiresAt: retry.map { now().addingTimeInterval($0) })
        }
    }

    public func probeReadiness() async -> BackendReadiness {
        guard binaryVerifier.verify(kind: .codexCLI, explicitPath: explicitBinaryPath).isValidOfficialSignature else {
            await terminateAndClearSession()
            return .unavailable(.runtimeMissingOrInvalid)
        }
        do {
            try directories.ensureIsolatedDirectory(directories.codexRuntimeHome)
            try directories.ensureIsolatedDirectory(directories.emptyWorkdir)
            if let existing = session, existing.process.isRunning {
                try directories.ensureIsolatedEmptyDirectory(existing.workdirHandle.directoryURL)
            }
        } catch {
            await terminateAndClearSession()
            return .unavailable(.runtimeMissingOrInvalid)
        }
        if let pending = pendingQuotaError {
            if let expiresAt = pending.expiresAt {
                if now() < expiresAt {
                    return .quotaOrRateLimited(retryAfterSeconds: Self.clampedRetryAfterSeconds(expiresAt.timeIntervalSince(now())))
                }
                pendingQuotaError = nil
            } else {
                return .quotaOrRateLimited(retryAfterSeconds: nil)
            }
        }
        let probeGen = invalidationGeneration
        do {
            _ = try await ensurePreflightedSession(abortToken: .never, startGen: probeGen)
            return probeGen == invalidationGeneration ? .ready : .authRequired
        } catch let cached as CachedPendingQuotaError {
            return probeGen != invalidationGeneration ? .authRequired : Self.readiness(for: cached.error)
        } catch let providerError as ProviderError {
            if probeGen != invalidationGeneration { return .authRequired }
            recordQuotaError(providerError); return Self.readiness(for: providerError)
        } catch {
            return probeGen != invalidationGeneration ? .authRequired : .networkError(String(describing: error))
        }
    }
    public func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsText: true, acceptsStillImages: configuration.effectiveAcceptsStillImages, acceptsLiveAudio: false, acceptsLiveVideo: false, supportsModelSpeedTiers: [], structuredOutput: .jsonSchema, supportsStreaming: true, contextWindowTokens: nil, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var modalities: Set<TransmittedModality> = [.systemPrompt, .userTranscript, .axOcrCandidates]
        if activeCustomRuleCount > 0 { modalities.insert(.customInstructions) }
        if imageAttached && configuration.effectiveAcceptsStillImages { modalities.insert(.stillImageROI) }
        return ProvenanceBadge(brainLabel: "Codex CLI (\(modelDisplay)) -> OpenAI (ChatGPT)", payerLabel: "ChatGPT Subscription (Codex CLI)", transmittedModalities: modalities, transmitsExternally: true, activeCustomRuleCount: activeCustomRuleCount, motorEnvironmentLabel: ProvenanceBadge.defaultMotorEnvironmentLabel)
    }

    public func countTokens(for payload: PromptPayload) async -> Int {
        ContextBudgeter.estimateTokensHeuristically(for: payload)
    }

    public nonisolated func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { await self.executeTurn(request: request, abortToken: abortToken, continuation: continuation) }
            abortToken.onAbort { task.cancel() }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func cancelActiveTurn() async {
        activeROIHandle?.unlinkNow()
        let context = activeTurnContext
        let currentSession = session
        let task = activeTurnTask
        task?.cancel()
        if let context, let currentSession, currentSession.process.isRunning {
            let interruptLine = try? CodexAppServerProtocol.makeTurnInterruptRequest(
                id: currentSession.allocateID(), threadID: context.threadID, turnID: context.turnID
            )
            if let interruptLine { try? await currentSession.process.writeLine(interruptLine) }
        }
        await task?.value
        if activeTurnTask == task { activeTurnTask = nil; activeTurnContext = nil }
    }

    // MARK: - Turn Execution

    private func consumeActivePendingQuotaError() -> ProviderError? {
        guard let pending = pendingQuotaError else { return nil }
        if let expiresAt = pending.expiresAt {
            let remaining = expiresAt.timeIntervalSince(now())
            if remaining > 0 { return .quotaOrRateLimited(retryAfterSeconds: remaining) }
            pendingQuotaError = nil; return nil
        }
        return pending.error
    }

    private func executeTurn(request: DecisionRequest, abortToken: AbortToken, continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation) async {
        let turnGen = invalidationGeneration
        if abortToken.isAborted || Task.isCancelled { continuation.finish(throwing: ProviderError.cancelled); return }
        while let prior = activeTurnTask {
            prior.cancel()
            turnWaiterCountForTesting += 1
            await prior.value
            turnWaiterCountForTesting -= 1
            if activeTurnTask == prior { activeTurnTask = nil; activeTurnContext = nil }
            if abortToken.isAborted || Task.isCancelled { continuation.finish(throwing: ProviderError.cancelled); return }
            guard turnGen == invalidationGeneration else { continuation.finish(throwing: ProviderError.authRequired); return }
        }
        if abortToken.isAborted || Task.isCancelled { continuation.finish(throwing: ProviderError.cancelled); return }
        guard turnGen == invalidationGeneration else { continuation.finish(throwing: ProviderError.authRequired); return }
        if let quotaErr = consumeActivePendingQuotaError() { continuation.finish(throwing: quotaErr); return }

        let worker = Task { [self] in
            var roiHandle: EphemeralROIScratchHandle?
            defer { roiHandle?.unlinkNow(); self.clearActiveROIHandle(matching: roiHandle) }
            do {
                try abortToken.throwIfAborted(); try Task.checkCancellation()
                let live = try await self.ensurePreflightedSession(abortToken: abortToken, startGen: turnGen)
                if let quotaErr = self.consumeActivePendingQuotaError() { throw CachedPendingQuotaError(error: quotaErr) }
                if self.configuration.effectiveAcceptsStillImages, let pngData = request.payload.roiImagePNG, !pngData.isEmpty {
                    let handle = try self.scratchManager.writeEphemeralPNG(pngData)
                    roiHandle = handle; self.setActiveROIHandle(handle)
                    abortToken.onAbort { _ = handle.unlinkNow() }
                }
                let rendered = PromptRenderer.render(payload: request.payload, includeSchemaGuidance: true, activeLanguageCode: request.activeLanguageCode)
                let capturedROI = roiHandle
                let rawJSON = try await withTaskCancellationHandler {
                    try await self.runContainedTurn(on: live, systemInstructions: rendered.stablePrefix, userText: rendered.dynamicObservationSection, localImagePath: capturedROI?.fileURL.path, abortToken: abortToken, onPreviewDelta: { delta in continuation.yield(.replyPreviewDelta(delta)) })
                } onCancel: { _ = capturedROI?.unlinkNow() }
                roiHandle?.unlinkNow(); roiHandle = nil; self.clearActiveROIHandle(matching: capturedROI)
                try abortToken.throwIfAborted(); try Task.checkCancellation()
                guard turnGen == self.invalidationGeneration else { throw ProviderError.authRequired }
                let decision = try StepDecisionJSONCodec.decodeValidatedStepDecision(from: rawJSON, knownCandidateIDs: Set(request.payload.candidates.map(\.id)))
                let promptTokens = await self.countTokens(for: request.payload)
                guard turnGen == self.invalidationGeneration else { throw ProviderError.authRequired }
                if let quotaErr = self.consumeActivePendingQuotaError() { throw CachedPendingQuotaError(error: quotaErr) }
                self.clearPendingQuotaError()
                continuation.yield(.completed(decision, promptTokens: promptTokens)); continuation.finish()
            } catch let cached as CachedPendingQuotaError {
                roiHandle?.unlinkNow()
                let cancelled = abortToken.isAborted || Task.isCancelled
                let invalidated = turnGen != self.invalidationGeneration
                continuation.finish(throwing: cancelled ? ProviderError.cancelled : (invalidated ? ProviderError.authRequired : cached.error))
            } catch let providerError as ProviderError {
                roiHandle?.unlinkNow()
                let cancelled = abortToken.isAborted || Task.isCancelled
                let invalidated = turnGen != self.invalidationGeneration
                if !cancelled && !invalidated { self.recordQuotaError(providerError) }
                continuation.finish(throwing: cancelled ? ProviderError.cancelled : (invalidated ? ProviderError.authRequired : providerError))
            } catch is CancellationError {
                roiHandle?.unlinkNow(); continuation.finish(throwing: ProviderError.cancelled)
            } catch {
                roiHandle?.unlinkNow()
                let cancelled = abortToken.isAborted || Task.isCancelled
                continuation.finish(throwing: cancelled ? ProviderError.cancelled : (turnGen != self.invalidationGeneration ? ProviderError.authRequired : ProviderError.networkError(String(describing: error))))
            }
        }
        activeTurnTask = worker
        abortToken.onAbort { worker.cancel() }
        await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        if activeTurnTask == worker { activeTurnTask = nil; activeTurnContext = nil }
    }
    private func clearPendingQuotaError() { pendingQuotaError = nil }

    private func setActiveROIHandle(_ handle: EphemeralROIScratchHandle?) { activeROIHandle = handle }
    private func clearActiveROIHandle(matching handle: EphemeralROIScratchHandle?) {
        guard let handle, activeROIHandle === handle else { return }
        activeROIHandle = nil
    }

    // MARK: - Startup Containment & Preflight

    private func acquirePreflightLock(abortToken: AbortToken) async throws {
        try abortToken.throwIfAborted(); try Task.checkCancellation()
        if !isPreflighting { isPreflighting = true; return }
        let waiterID = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                if abortToken.isAborted || Task.isCancelled { cont.resume(returning: false); return }
                if !isPreflighting { isPreflighting = true; cont.resume(returning: true); return }
                preflightWaiters.append((id: waiterID, cont: cont))
                abortToken.onAbort { Task { await self.cancelPreflightWaiter(id: waiterID) } }
            }
        } onCancel: { Task { await self.cancelPreflightWaiter(id: waiterID) } }
        guard acquired else { throw ProviderError.cancelled }
        if abortToken.isAborted || Task.isCancelled { releasePreflightLock(); throw ProviderError.cancelled }
    }
    private func cancelPreflightWaiter(id: UUID) {
        if let idx = preflightWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = preflightWaiters.remove(at: idx); waiter.cont.resume(returning: false)
        }
    }
    private func releasePreflightLock() {
        if !preflightWaiters.isEmpty { let next = preflightWaiters.removeFirst(); next.cont.resume(returning: true) }
        else { isPreflighting = false }
    }

    internal var preflightWaiterCountForTesting: Int { preflightWaiters.count }

    private func ensurePreflightedSession(abortToken: AbortToken, startGen: UInt64? = nil) async throws -> LiveSession {
        let startGen = startGen ?? invalidationGeneration
        try await acquirePreflightLock(abortToken: abortToken)
        defer { releasePreflightLock() }
        guard startGen == invalidationGeneration else { throw ProviderError.authRequired }
        if let quotaErr = consumeActivePendingQuotaError() { throw CachedPendingQuotaError(error: quotaErr) }
        var live: LiveSession
        if let existing = session, existing.process.isRunning {
            do {
                try directories.ensureIsolatedDirectory(directories.codexRuntimeHome)
                try directories.ensureIsolatedEmptyDirectory(existing.workdirHandle.directoryURL)
            } catch {
                await terminateLiveSession(existing)
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            if preflightPassedInstanceID == existing.instanceID { return existing }
            live = existing
        } else {
            await terminateAndClearSession()
            let verification = binaryVerifier.verify(kind: .codexCLI, explicitPath: explicitBinaryPath)
            guard verification.isValidOfficialSignature, let binaryPath = verification.resolvedPath else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            let workdirHandle: EphemeralEmptyWorkdirHandle
            do {
                try directories.ensureIsolatedDirectory(directories.codexRuntimeHome)
                try directories.ensureIsolatedDirectory(directories.ephemeralROIDir)
                _ = try scratchManager.sweepStalePNGFiles()
                workdirHandle = try directories.allocateFreshEmptyWorkdir()
            } catch { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }
            let env = CLISubprocessEnvironmentBuilder.build(for: .codexCLI, isolatedRuntimeDirectory: directories.codexRuntimeHome, hostEnvironment: hostEnvironment)
            let launchConfig = CLISubprocessLaunchConfiguration(executablePath: binaryPath, arguments: CodexAppServerProtocol.buildServerArguments(), workingDirectoryURL: workdirHandle.directoryURL, environment: env)
            let process: any CLILineSubprocess
            do {
                process = try await launchVerifiedCLISubprocess(kind: .codexCLI, configuration: launchConfig, launcher: launcher, binaryVerifier: binaryVerifier).process
            } catch {
                _ = workdirHandle.cleanupNow()
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            live = LiveSession(process: process, workdirHandle: workdirHandle)
            guard startGen == invalidationGeneration else { await terminateLiveSession(live); throw ProviderError.authRequired }
            connectingSessions[live.instanceID] = live
            // Handshake + containment verification BEFORE saving `self.session`.
            do {
                try await performHandshakeAndContainmentCheck(on: live, abortToken: abortToken)
            } catch {
                await terminateLiveSession(live)
                if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
                if startGen != invalidationGeneration { throw ProviderError.authRequired }
                if let pErr = error as? ProviderError { recordQuotaError(pErr); throw pErr }
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            connectingSessions.removeValue(forKey: live.instanceID)
            guard startGen == invalidationGeneration, live.process.isRunning else {
                await terminateLiveSession(live); throw ProviderError.authRequired
            }
            if let existing = self.session, existing !== live, existing.process.isRunning {
                await live.process.terminate(graceSeconds: 0.25); _ = live.workdirHandle.cleanupNow()
                live = existing
                if preflightPassedInstanceID == existing.instanceID { return existing }
            } else {
                if let stale = self.session, stale !== live { await terminateLiveSession(stale) }
                self.session = live
            }
        }

        // Check 1: account/read (fail closed on malformed payload or non-ChatGPT billed account)
        let acctResult: [String: Any]?
        do {
            let acctID = live.allocateID()
            try await sendLine(CodexAppServerProtocol.encodeRequest(id: acctID, method: "account/read", params: [:]), on: live)
            acctResult = try await waitForResponse(id: acctID, on: live, abortToken: abortToken)
        } catch {
            if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
            if startGen != invalidationGeneration { throw ProviderError.authRequired }
            if let pErr = error as? ProviderError { recordQuotaError(pErr) }
            throw error
        }
        let acctParsed = CodexAppServerProtocol.parseAccountReadResult(acctResult)
        if acctParsed.invalidResponseReason != nil {
            await terminateLiveSession(live)
            throw startGen != invalidationGeneration ? ProviderError.authRequired : ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        guard acctParsed.isSignedIn else { throw ProviderError.authRequired }

        // Check 2: strict tool-absence bait turn
        let baitJSON: String
        do {
            baitJSON = try await runContainedTurn(on: live, systemInstructions: CLIToolBaitPreflight.systemContract, userText: CLIToolBaitPreflight.prompt, localImagePath: nil, abortToken: abortToken, onPreviewDelta: { _ in })
        } catch {
            if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
            if startGen != invalidationGeneration { throw ProviderError.authRequired }
            if let pErr = error as? ProviderError { recordQuotaError(pErr) }
            throw error
        }
        do {
            let baitDecision = try StepDecisionJSONCodec.decodeValidatedStepDecision(from: baitJSON)
            guard CLIToolBaitPreflight.validateBaitDecision(baitDecision) else {
                await terminateLiveSession(live); throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
        } catch let error as ProviderError {
            await terminateLiveSession(live)
            if startGen != invalidationGeneration { throw ProviderError.authRequired }
            if case .modelUnavailable = error { throw error }
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        } catch {
            await terminateLiveSession(live)
            throw startGen != invalidationGeneration ? ProviderError.authRequired : ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }

        guard startGen == invalidationGeneration, live.process.isRunning else {
            await terminateLiveSession(live); throw ProviderError.authRequired
        }
        preflightPassedInstanceID = live.instanceID
        return live
    }

    private func performHandshakeAndContainmentCheck(on live: LiveSession, abortToken: AbortToken) async throws {
        let initID = live.allocateID()
        try await sendLine(CodexAppServerProtocol.makeInitializeRequest(id: initID), on: live)
        _ = try await waitForResponse(id: initID, on: live, abortToken: abortToken)
        try await sendLine(CodexAppServerProtocol.encodeNotification(method: "initialized"), on: live)
        let mcpID = live.allocateID()
        try await sendLine(CodexAppServerProtocol.makeMCPServerStatusListRequest(id: mcpID), on: live)
        let mcpResult = try await waitForResponse(id: mcpID, on: live, abortToken: abortToken)
        guard CodexAppServerProtocol.validateMCPServerStatusResult(mcpResult) == nil else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        let cfgID = live.allocateID()
        try await sendLine(CodexAppServerProtocol.makeConfigReadRequest(id: cfgID), on: live)
        let cfgResult = try await waitForResponse(id: cfgID, on: live, abortToken: abortToken)
        guard CodexAppServerProtocol.validateConfigReadResult(cfgResult) == nil else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
    }

    // MARK: - JSON-RPC Turn Loop & Containment Enforcement

    private func runContainedTurn(on live: LiveSession, systemInstructions: String, userText: String, localImagePath: String?, abortToken: AbortToken, onPreviewDelta: @Sendable (String) -> Void) async throws -> String {
        let threadReqID = live.allocateID()
        try await sendLine(CodexAppServerProtocol.makeThreadStartRequest(id: threadReqID, model: modelDisplay, emptyWorkdirPath: live.workdirHandle.directoryURL.path, baseInstructions: systemInstructions), on: live)
        let threadResult = try await waitForResponse(id: threadReqID, on: live, abortToken: abortToken)
        guard let threadID = CodexAppServerProtocol.parseThreadID(from: threadResult) else {
            await terminateLiveSession(live)
            throw ProviderError.networkError("Codex app-server did not return a thread ID.")
        }

        let turnReqID = live.allocateID()
        try await sendLine(CodexAppServerProtocol.makeTurnStartRequest(id: turnReqID, threadID: threadID, text: userText, localImagePath: localImagePath, outputSchema: StepDecisionJSONCodec.schemaObject()), on: live)
        let turnResult = try await waitForResponse(id: turnReqID, on: live, abortToken: abortToken)
        guard let turnID = CodexAppServerProtocol.parseTurnID(from: turnResult) else {
            await terminateLiveSession(live)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        activeTurnContext = (threadID: threadID, turnID: turnID)
        defer { activeTurnContext = nil }

        var outputBuffer = "", emittedPreview = "", completedAgentMessageText: String?

        while true {
            if abortToken.isAborted || Task.isCancelled {
                if session === live { activeROIHandle?.unlinkNow() }
                await sendInterruptBestEffort(on: live, threadID: threadID, turnID: turnID)
                await terminateLiveSession(live)
                throw ProviderError.cancelled
            }
            guard let line = await live.process.nextLine() else {
                if session === live { activeROIHandle?.unlinkNow() }
                await terminateLiveSession(live)
                if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
                throw ProviderError.networkError("Codex app-server exited before completing the turn.")
            }
            let message = CodexAppServerProtocol.parseIncomingLine(line)
            if CodexAppServerProtocol.forbiddenToolReason(for: message) != nil || CodexAppServerProtocol.isModelRerouted(message) {
                if session === live { activeROIHandle?.unlinkNow() }
                await sendInterruptBestEffort(on: live, threadID: threadID, turnID: turnID)
                await terminateLiveSession(live)
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            switch message {
            case .notification(let method, let params):
                if method == "item/agentMessage/delta" {
                    guard (params["threadId"] as? String) == threadID, (params["turnId"] as? String) == turnID,
                          let delta = params["delta"] as? String, !delta.isEmpty else { continue }
                    outputBuffer.append(delta)
                    StepDecisionJSONCodec.emitIncrementalReplyPreview(
                        from: outputBuffer, emittedSoFar: &emittedPreview, onPreviewDelta: onPreviewDelta
                    )
                } else if method == "item/completed" {
                    guard (params["threadId"] as? String) == threadID, (params["turnId"] as? String) == turnID,
                          let text = CodexAppServerProtocol.parseCompletedAgentMessageText(from: params) else { continue }
                    completedAgentMessageText = text
                } else if method == "error" {
                    if let msgThreadID = params["threadId"] as? String, msgThreadID != threadID { continue }
                    if let msgTurnID = params["turnId"] as? String, msgTurnID != turnID { continue }
                    if !((params["willRetry"] as? Bool) ?? false), let errObj = params["error"] as? [String: Any] {
                        throw CodexAppServerProtocol.mapErrorToProviderError(
                            code: CodexAppServerProtocol.extractCodexErrorCode(from: errObj),
                            message: errObj["message"] as? String
                        )
                    }
                } else if method == "turn/completed" {
                    let completed = CodexAppServerProtocol.parseTurnCompleted(from: params)
                    guard completed.threadID == threadID, completed.turnID == turnID else { continue }
                    if completed.status == "completed" { return completedAgentMessageText ?? outputBuffer }
                    if completed.status == "failed" {
                        throw CodexAppServerProtocol.mapErrorToProviderError(code: completed.errorCode, message: completed.errorMessage)
                    }
                    if completed.status == "interrupted" { throw ProviderError.cancelled }
                    throw ProviderError.networkError("Codex turn ended with unexpected status '\(completed.status)'.")
                }
            case .serverRequest, .response, .malformed:
                continue
            }
        }
    }

    private func waitForResponse(id expectedID: Int, on live: LiveSession, abortToken: AbortToken) async throws -> [String: Any]? {
        while true {
            if abortToken.isAborted || Task.isCancelled {
                if session === live { activeROIHandle?.unlinkNow() }
                await terminateLiveSession(live)
                throw ProviderError.cancelled
            }
            guard let line = await live.process.nextLine() else {
                if session === live { activeROIHandle?.unlinkNow() }
                await terminateLiveSession(live)
                if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
                throw ProviderError.networkError("Codex app-server terminated unexpectedly.")
            }
            let message = CodexAppServerProtocol.parseIncomingLine(line)
            if CodexAppServerProtocol.forbiddenToolReason(for: message) != nil || CodexAppServerProtocol.isModelRerouted(message) {
                if session === live { activeROIHandle?.unlinkNow() }
                await terminateLiveSession(live)
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            switch message {
            case .response(let id, let result, let error) where id == expectedID:
                if let error {
                    let code = CodexAppServerProtocol.extractCodexErrorCode(from: error)
                    throw CodexAppServerProtocol.mapErrorToProviderError(
                        code: code, message: error["message"] as? String
                    )
                }
                return result
            default:
                continue
            }
        }
    }

    private func sendLine(_ line: String, on live: LiveSession) async throws {
        do {
            try await live.process.writeLine(line)
        } catch is CancellationError {
            if session === live { activeROIHandle?.unlinkNow() }
            await terminateLiveSession(live)
            throw ProviderError.cancelled
        } catch {
            if session === live { activeROIHandle?.unlinkNow() }
            await terminateLiveSession(live)
            if Task.isCancelled { throw ProviderError.cancelled }
            throw ProviderError.networkError("Failed writing to Codex app-server stdin.")
        }
    }

    private func sendInterruptBestEffort(on live: LiveSession, threadID: String, turnID: String) async {
        if let line = try? CodexAppServerProtocol.makeTurnInterruptRequest(id: live.allocateID(), threadID: threadID, turnID: turnID) {
            try? await live.process.writeLine(line)
        }
    }

    private func terminateLiveSession(_ target: LiveSession) async {
        if session === target { activeROIHandle?.unlinkNow(); preflightPassedInstanceID = nil; activeTurnContext = nil; session = nil }
        connectingSessions.removeValue(forKey: target.instanceID)
        await target.process.terminate(graceSeconds: 0.25); _ = target.workdirHandle.cleanupNow()
    }

    private func terminateAndClearSession(including extra: LiveSession? = nil) async {
        activeROIHandle?.unlinkNow()
        preflightPassedInstanceID = nil
        activeTurnContext = nil
        let existing = session
        session = nil
        if let existing {
            await existing.process.terminate(graceSeconds: 0.25)
            _ = existing.workdirHandle.cleanupNow()
        }
        if let extra, extra !== existing {
            await extra.process.terminate(graceSeconds: 0.25)
            _ = extra.workdirHandle.cleanupNow()
        }
    }

    private static func clampedRetryAfterSeconds(_ seconds: TimeInterval) -> Int {
        guard seconds.isFinite else { return Int.max }
        let ceiled = ceil(seconds)
        return ceiled <= 0 ? 0 : (Int(exactly: ceiled) ?? Int.max)
    }

    private static func readiness(for error: ProviderError) -> BackendReadiness {
        switch error {
        case .modelUnavailable(let reason): return .unavailable(reason)
        case .authRequired: return .authRequired
        case .quotaOrRateLimited(let retry): return .quotaOrRateLimited(retryAfterSeconds: retry.map { Self.clampedRetryAfterSeconds($0) })
        case .networkError(let detail): return .networkError(detail)
        case .crossOriginRedirectRefused(_, _, let code): return .networkError("Redirect (\(code)) refused.")
        case .invalidStructuredOutput, .cancelled: return .unavailable(.runtimeMissingOrInvalid)
        }
    }
}
