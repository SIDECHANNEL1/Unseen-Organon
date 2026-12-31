import Darwin
import Foundation
import os
import SkydiveCore

public actor ClaudeCodeHostBackend: ModelBackend {
    public nonisolated let id: BackendID
    public nonisolated let latencyClass: BackendLatencyClass = .classCOfficialCLIRuntime

    private struct VerifiedBinaryIdentity: Equatable {
        let resolvedPath: String
        let device: dev_t
        let inode: ino_t
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let fileSize: off_t
    }

    private let configuration: EndpointConfiguration
    private let binaryVerifier: any CLIBinaryVerifying
    private let launcher: any CLISubprocessLaunching
    private let directories: CLIIsolatedRuntimeDirectories
    private let explicitBinaryPath: String?
    private let hostEnvironment: [String: String]
    private let sessionRegistry: CLIRuntimeSessionRegistry
    private let registryToken = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private let now: @Sendable () -> Date

    private var verifiedPassedBinaryIdentity: VerifiedBinaryIdentity?
    private var invalidationGeneration: UInt64 = 0
    private var activeProcesses: [UUID: any CLILineSubprocess] = [:]
    private struct CachedPendingQuotaError: Error { let error: ProviderError }
    private var activeTurnTask: Task<Void, Never>?
    private var pendingQuotaError: (error: ProviderError, expiresAt: Date?)?
    internal private(set) var turnWaiterCountForTesting = 0

    public init(configuration: EndpointConfiguration, binaryVerifier: any CLIBinaryVerifying = CLIBinarySignatureVerifier(), launcher: any CLISubprocessLaunching = FoundationCLISubprocessLauncher(), directories: CLIIsolatedRuntimeDirectories = .default, explicitBinaryPath: String? = nil, hostEnvironment: [String: String] = ProcessInfo.processInfo.environment, sessionRegistry: CLIRuntimeSessionRegistry = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.id = .claudeCodeCLI(endpointID: configuration.id)
        self.configuration = configuration
        self.binaryVerifier = binaryVerifier
        self.launcher = launcher
        self.directories = directories
        self.explicitBinaryPath = explicitBinaryPath
        self.hostEnvironment = hostEnvironment
        self.sessionRegistry = sessionRegistry
        self.now = now
        let token = sessionRegistry.register(kind: .claudeCodeCLI) { [weak self] in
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
        return trimmed.isEmpty ? (EndpointPreset.claudeCodeCLI.defaultModelIdentifier ?? "sonnet") : trimmed
    }

    public func invalidateSession() async {
        invalidationGeneration &+= 1
        verifiedPassedBinaryIdentity = nil
        pendingQuotaError = nil
        let procs = Array(activeProcesses.values); activeProcesses.removeAll()
        for proc in procs { await proc.terminate(graceSeconds: 0.25) }
    }

    private func clearPreflightCache(ifGenerationMatches gen: UInt64?) {
        if let gen, gen != invalidationGeneration { return }
        verifiedPassedBinaryIdentity = nil
    }

    public func probeReadiness() async -> BackendReadiness {
        let probeGen = invalidationGeneration
        guard binaryVerifier.verify(kind: .claudeCodeCLI, explicitPath: explicitBinaryPath).isValidOfficialSignature else {
            clearPreflightCache(ifGenerationMatches: probeGen)
            return .unavailable(.runtimeMissingOrInvalid)
        }
        do {
            try directories.ensureIsolatedDirectory(directories.claudeRuntimeConfig)
            try directories.ensureIsolatedDirectory(directories.emptyWorkdir)
        } catch {
            clearPreflightCache(ifGenerationMatches: probeGen)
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
        do {
            _ = try await ensurePreflightedBinaryPath(abortToken: .never, startGen: probeGen)
            return probeGen == invalidationGeneration ? .ready : .authRequired
        } catch let cached as CachedPendingQuotaError {
            return probeGen != invalidationGeneration ? .authRequired : Self.readiness(for: cached.error)
        } catch let providerError as ProviderError {
            if probeGen != invalidationGeneration { return .authRequired }
            recordQuotaError(providerError)
            return Self.readiness(for: providerError)
        } catch {
            return probeGen != invalidationGeneration ? .authRequired : .networkError(String(describing: error))
        }
    }
    private func recordQuotaError(_ error: ProviderError) {
        if case .quotaOrRateLimited(let retry) = error { pendingQuotaError = (error: error, expiresAt: retry.map { now().addingTimeInterval($0) }) }
    }
    private func clearPendingQuotaError() { pendingQuotaError = nil }
    public func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsText: true, acceptsStillImages: configuration.effectiveAcceptsStillImages, acceptsLiveAudio: false, acceptsLiveVideo: false, supportsModelSpeedTiers: [], structuredOutput: .jsonSchema, supportsStreaming: true, contextWindowTokens: nil, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var modalities: Set<TransmittedModality> = [.systemPrompt, .userTranscript, .axOcrCandidates]
        if activeCustomRuleCount > 0 { modalities.insert(.customInstructions) }
        if imageAttached && configuration.effectiveAcceptsStillImages { modalities.insert(.stillImageROI) }
        return ProvenanceBadge(brainLabel: "Claude Code CLI (\(modelDisplay)) -> Anthropic (Claude)", payerLabel: "Claude Subscription (Claude Code CLI)", transmittedModalities: modalities, transmitsExternally: true, activeCustomRuleCount: activeCustomRuleCount, motorEnvironmentLabel: ProvenanceBadge.defaultMotorEnvironmentLabel)
    }

    public func countTokens(for payload: PromptPayload) async -> Int {
        ContextBudgeter.estimateTokensHeuristically(for: payload)
    }

    public nonisolated func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executeTurn(request: request, abortToken: abortToken, continuation: continuation)
            }
            abortToken.onAbort { task.cancel() }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func cancelActiveTurn() async {
        let task = activeTurnTask
        task?.cancel()
        let procs = Array(activeProcesses.values); activeProcesses.removeAll()
        for proc in procs { await proc.terminate(graceSeconds: 0.25) }
        await task?.value
        if activeTurnTask == task { activeTurnTask = nil }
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

    private func executeTurn(
        request: DecisionRequest,
        abortToken: AbortToken,
        continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation
    ) async {
        let turnGen = invalidationGeneration
        if abortToken.isAborted || Task.isCancelled {
            continuation.finish(throwing: ProviderError.cancelled)
            return
        }
        while let prior = activeTurnTask {
            prior.cancel()
            turnWaiterCountForTesting += 1
            await prior.value
            turnWaiterCountForTesting -= 1
            if activeTurnTask == prior { activeTurnTask = nil }
            if abortToken.isAborted || Task.isCancelled {
                continuation.finish(throwing: ProviderError.cancelled)
                return
            }
            guard turnGen == invalidationGeneration else {
                continuation.finish(throwing: ProviderError.authRequired)
                return
            }
        }
        if abortToken.isAborted || Task.isCancelled {
            continuation.finish(throwing: ProviderError.cancelled)
            return
        }
        guard turnGen == invalidationGeneration else {
            continuation.finish(throwing: ProviderError.authRequired)
            return
        }
        if let quotaErr = consumeActivePendingQuotaError() {
            continuation.finish(throwing: quotaErr)
            return
        }

        let worker = Task { [self] in
            do {
                try abortToken.throwIfAborted()
                try Task.checkCancellation()

                let binaryPath = try await self.ensurePreflightedBinaryPath(abortToken: abortToken, startGen: turnGen)
                if let quotaErr = self.consumeActivePendingQuotaError() { throw CachedPendingQuotaError(error: quotaErr) }
                let rendered = PromptRenderer.render(payload: request.payload, includeSchemaGuidance: true, activeLanguageCode: request.activeLanguageCode)
                // Keep custom rules strictly off argv (`--system-prompt`); deliver them via stdin stream-json.
                let stdinUserText = [rendered.globalRulesSection, rendered.perAppRulesSection, rendered.dynamicObservationSection].joined(separator: "\n\n")
                let roiData = self.configuration.effectiveAcceptsStillImages ? request.payload.roiImagePNG : nil
                let turnResult = try await self.runContainedTurn(binaryPath: binaryPath, systemPrompt: rendered.staticSystemAndSchemaPrefix, userText: stdinUserText, roiImagePNG: roiData, knownCandidateIDs: Set(request.payload.candidates.map(\.id)), abortToken: abortToken, startGen: turnGen, onPreviewDelta: { delta in continuation.yield(.replyPreviewDelta(delta)) })

                try abortToken.throwIfAborted()
                try Task.checkCancellation()
                guard turnGen == self.invalidationGeneration else { throw ProviderError.authRequired }

                let promptTokens: Int
                if let reported = turnResult.inputTokens, reported > 0 { promptTokens = reported }
                else { promptTokens = await self.countTokens(for: request.payload) }
                guard turnGen == self.invalidationGeneration else { throw ProviderError.authRequired }
                if let quotaErr = self.consumeActivePendingQuotaError() { throw CachedPendingQuotaError(error: quotaErr) }
                self.clearPendingQuotaError()
                continuation.yield(.completed(turnResult.decision, promptTokens: promptTokens))
                continuation.finish()
            } catch let cached as CachedPendingQuotaError {
                let cancelled = abortToken.isAborted || Task.isCancelled
                let invalidated = turnGen != self.invalidationGeneration
                continuation.finish(throwing: cancelled ? ProviderError.cancelled : (invalidated ? ProviderError.authRequired : cached.error))
            } catch let providerError as ProviderError {
                let cancelled = abortToken.isAborted || Task.isCancelled
                let invalidated = turnGen != self.invalidationGeneration
                if !cancelled && !invalidated { self.recordQuotaError(providerError) }
                continuation.finish(throwing: cancelled ? ProviderError.cancelled : (invalidated ? ProviderError.authRequired : providerError))
            } catch is CancellationError {
                continuation.finish(throwing: ProviderError.cancelled)
            } catch {
                let cancelled = abortToken.isAborted || Task.isCancelled
                continuation.finish(throwing: cancelled ? ProviderError.cancelled : (turnGen != self.invalidationGeneration ? ProviderError.authRequired : ProviderError.networkError(String(describing: error))))
            }
        }
        activeTurnTask = worker
        abortToken.onAbort { worker.cancel() }
        await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        if activeTurnTask == worker { activeTurnTask = nil }
    }

    // MARK: - Two-Check Startup Preflight

    private static func binaryIdentity(atPath path: String) -> VerifiedBinaryIdentity? {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return VerifiedBinaryIdentity(
            resolvedPath: path,
            device: st.st_dev,
            inode: st.st_ino,
            mtimeSeconds: st.st_mtimespec.tv_sec,
            mtimeNanoseconds: st.st_mtimespec.tv_nsec,
            fileSize: st.st_size
        )
    }

    private func ensurePreflightedBinaryPath(abortToken: AbortToken, startGen: UInt64? = nil) async throws -> String {
        let gen = startGen ?? invalidationGeneration
        let verification = binaryVerifier.verify(kind: .claudeCodeCLI, explicitPath: explicitBinaryPath)
        guard verification.isValidOfficialSignature, let binaryPath = verification.resolvedPath else {
            clearPreflightCache(ifGenerationMatches: gen)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        do {
            try directories.ensureIsolatedDirectory(directories.claudeRuntimeConfig)
            try directories.ensureIsolatedDirectory(directories.emptyWorkdir)
        } catch {
            clearPreflightCache(ifGenerationMatches: gen)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        // Check 1: Always re-verify `claude auth status` (strict subscription billing allowlist).
        let authOutcome = try await checkAuthStatus(binaryPath: binaryPath, startGen: gen)
        guard gen == invalidationGeneration else {
            throw ProviderError.authRequired
        }
        switch authOutcome {
        case .signedIn: break
        case .signedOut:
            clearPreflightCache(ifGenerationMatches: gen)
            throw ProviderError.authRequired
        case .invalid:
            clearPreflightCache(ifGenerationMatches: gen)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        let currentIdentity = Self.binaryIdentity(atPath: binaryPath)
        if let currentIdentity, verifiedPassedBinaryIdentity == currentIdentity {
            return binaryPath
        }
        // Check 2: strict tool-absence bait turn verifying system/init containment + zero disallowed tool_use
        do {
            let baitResult = try await runContainedTurn(binaryPath: binaryPath, systemPrompt: CLIToolBaitPreflight.systemContract, userText: CLIToolBaitPreflight.prompt, roiImagePNG: nil, knownCandidateIDs: nil, abortToken: abortToken, startGen: gen, onPreviewDelta: { _ in })
            guard gen == invalidationGeneration else {
                throw ProviderError.authRequired
            }
            guard CLIToolBaitPreflight.validateBaitDecision(baitResult.decision) else {
                clearPreflightCache(ifGenerationMatches: gen)
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
        } catch let cached as CachedPendingQuotaError {
            if abortToken.isAborted || Task.isCancelled { clearPreflightCache(ifGenerationMatches: gen); throw ProviderError.cancelled }
            if gen != invalidationGeneration { throw ProviderError.authRequired }
            clearPreflightCache(ifGenerationMatches: gen)
            throw cached
        } catch let error as ProviderError {
            if abortToken.isAborted || Task.isCancelled { clearPreflightCache(ifGenerationMatches: gen); throw ProviderError.cancelled }
            if gen != invalidationGeneration { throw ProviderError.authRequired }
            clearPreflightCache(ifGenerationMatches: gen)
            if case .invalidStructuredOutput = error { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }
            throw error
        }
        guard gen == invalidationGeneration else {
            throw ProviderError.authRequired
        }
        verifiedPassedBinaryIdentity = currentIdentity
        return binaryPath
    }

    private func checkAuthStatus(binaryPath: String, startGen: UInt64) async throws -> ClaudeAuthStatusOutcome {
        let workdirHandle: EphemeralEmptyWorkdirHandle
        do {
            try directories.ensureIsolatedDirectory(directories.claudeRuntimeConfig)
            workdirHandle = try directories.allocateFreshEmptyWorkdir()
        } catch { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }
        defer { _ = workdirHandle.cleanupNow() }

        let env = CLISubprocessEnvironmentBuilder.build(for: .claudeCodeCLI, isolatedRuntimeDirectory: directories.claudeRuntimeConfig, hostEnvironment: hostEnvironment)
        let config = CLISubprocessLaunchConfiguration(executablePath: binaryPath, arguments: ["auth", "status"], workingDirectoryURL: workdirHandle.directoryURL, environment: env)
        let launched = try await launchVerifiedCLISubprocess(kind: .claudeCodeCLI, configuration: config, launcher: launcher, binaryVerifier: binaryVerifier)
        let proc = launched.process
        guard startGen == invalidationGeneration else { await proc.terminate(graceSeconds: 0.25); throw ProviderError.authRequired }
        let procID = UUID(); activeProcesses[procID] = proc
        defer { activeProcesses.removeValue(forKey: procID) }
        var lines: [String] = []
        while let line = await proc.nextLine() {
            if Task.isCancelled { await proc.terminate(graceSeconds: 0.25); throw ProviderError.cancelled }
            if startGen != invalidationGeneration { await proc.terminate(graceSeconds: 0.25); throw ProviderError.authRequired }
            lines.append(line)
        }
        if Task.isCancelled { await proc.terminate(graceSeconds: 0.25); throw ProviderError.cancelled }
        if startGen != invalidationGeneration { await proc.terminate(graceSeconds: 0.25); throw ProviderError.authRequired }
        let exitCode = await proc.waitForExit()
        if Task.isCancelled { throw ProviderError.cancelled }
        if startGen != invalidationGeneration { throw ProviderError.authRequired }
        return ClaudeCodeStreamProtocol.parseAuthStatusJSON(stdout: lines.joined(separator: "\n"), stderr: proc.stderrSnapshot(), exitCode: exitCode)
    }

    // MARK: - Contained Stream-JSON Turn Execution

    private func runContainedTurn(binaryPath: String, systemPrompt: String, userText: String, roiImagePNG: Data?, knownCandidateIDs: Set<String>?, abortToken: AbortToken, startGen: UInt64? = nil, onPreviewDelta: @Sendable (String) -> Void) async throws -> (decision: StepDecision, inputTokens: Int?) {
        let workdirHandle: EphemeralEmptyWorkdirHandle
        do {
            try directories.ensureIsolatedDirectory(directories.claudeRuntimeConfig)
            workdirHandle = try directories.allocateFreshEmptyWorkdir()
        } catch {
            clearPreflightCache(ifGenerationMatches: startGen)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        defer { _ = workdirHandle.cleanupNow() }

        let env = CLISubprocessEnvironmentBuilder.build(for: .claudeCodeCLI, isolatedRuntimeDirectory: directories.claudeRuntimeConfig, hostEnvironment: hostEnvironment)
        let args = ClaudeCodeStreamProtocol.buildTurnArguments(model: modelDisplay, systemPrompt: systemPrompt, schemaJSON: StepDecisionJSONCodec.schemaJSONString())
        let launchConfig = CLISubprocessLaunchConfiguration(executablePath: binaryPath, arguments: args, workingDirectoryURL: workdirHandle.directoryURL, environment: env)
        let launched = try await launchVerifiedCLISubprocess(kind: .claudeCodeCLI, configuration: launchConfig, launcher: launcher, binaryVerifier: binaryVerifier)
        let proc = launched.process
        if let startGen, startGen != invalidationGeneration { await proc.terminate(graceSeconds: 0.25); throw ProviderError.authRequired }
        let procID = UUID(); activeProcesses[procID] = proc
        defer { activeProcesses.removeValue(forKey: procID) }

        let userLine = try ClaudeCodeStreamProtocol.encodeUserMessageLine(text: userText, roiImagePNG: roiImagePNG)
        do {
            try await proc.writeLine(userLine)
        } catch {
            await proc.terminate(graceSeconds: 0.25)
            if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
            if let startGen, startGen != invalidationGeneration { throw ProviderError.authRequired }
            throw error
        }
        await proc.closeStdin()

        var sawValidInit = false
        var sawSyntheticInitModel = false
        var partialJSONBuffer = ""
        var emittedPreview = ""
        var assistantStructuredData: Data?
        var resultStructuredData: Data?
        var assistantText: String?
        var resultText: String?
        var pendingAPIError: ProviderError?
        var inputTokens: Int?

        while let line = await proc.nextLine() {
            if abortToken.isAborted || Task.isCancelled {
                await proc.terminate(graceSeconds: 0.25)
                throw ProviderError.cancelled
            }
            if let startGen, startGen != invalidationGeneration {
                await proc.terminate(graceSeconds: 0.25)
                throw ProviderError.authRequired
            }
            let parsedAt = now()
            switch ClaudeCodeStreamProtocol.parseStreamLine(line, now: parsedAt) {
            case .systemInit(let tools, let mcpCount, let hasTools, let hasMCP, let hasNonString, let apiKeySource, let authMethod, let model):
                if ClaudeCodeStreamProtocol.validateInitContainment(
                    tools: tools, mcpServerCount: mcpCount, hasToolsField: hasTools,
                    hasMCPServersField: hasMCP, hasNonStringToolEntry: hasNonString,
                    apiKeySource: apiKeySource, authMethod: authMethod
                ) != nil {
                    clearPreflightCache(ifGenerationMatches: startGen)
                    await proc.terminate(graceSeconds: 0.25)
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }
                if model?.trimmingCharacters(in: .whitespacesAndNewlines) == "<synthetic>" {
                    sawSyntheticInitModel = true
                }
                sawValidInit = true

            case .streamToolUseStart(let name):
                if name != ClaudeCodeStreamProtocol.allowedToolName {
                    clearPreflightCache(ifGenerationMatches: startGen)
                    await proc.terminate(graceSeconds: 0.25)
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }

            case .rateLimitEvent(let status, let retryAfter):
                if status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "rejected" {
                    let expiresAt = retryAfter.map { parsedAt.addingTimeInterval($0) }
                    await proc.terminate(graceSeconds: 0.25)
                    if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
                    if let startGen, startGen != invalidationGeneration { throw ProviderError.authRequired }
                    if let expiresAt {
                        let remaining = max(0, expiresAt.timeIntervalSince(now()))
                        let err = ProviderError.quotaOrRateLimited(retryAfterSeconds: remaining)
                        if remaining > 0 { pendingQuotaError = (error: err, expiresAt: expiresAt) }
                        throw CachedPendingQuotaError(error: err)
                    } else {
                        let err = ProviderError.quotaOrRateLimited(retryAfterSeconds: nil)
                        pendingQuotaError = (error: err, expiresAt: nil)
                        throw CachedPendingQuotaError(error: err)
                    }
                }

            case .streamPartialJSONDelta(let delta):
                partialJSONBuffer.append(delta)
                StepDecisionJSONCodec.emitIncrementalReplyPreview(
                    from: partialJSONBuffer, emittedSoFar: &emittedPreview, onPreviewDelta: onPreviewDelta
                )

            case .streamTextDelta(let delta):
                if partialJSONBuffer.isEmpty && !delta.isEmpty {
                    emittedPreview.append(delta)
                    onPreviewDelta(delta)
                }

            case .assistantMessage(let soData, let forbiddenTools, let text, let errCode, let isAPIError, let tokens):
                if !forbiddenTools.isEmpty {
                    clearPreflightCache(ifGenerationMatches: startGen)
                    await proc.terminate(graceSeconds: 0.25)
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }
                if let soData { assistantStructuredData = soData }
                if let text, !text.isEmpty { assistantText = text }
                if let tokens, tokens > 0 { inputTokens = tokens }
                if isAPIError || errCode != nil {
                    let mapped = ClaudeCodeStreamProtocol.mapErrorToProviderError(
                        errorCode: errCode, resultText: text, errorMessages: [], apiErrorStatus: nil
                    )
                    if mapped == .authRequired { clearPreflightCache(ifGenerationMatches: startGen) }
                    pendingAPIError = mapped
                }

            case .result(let isError, _, let soData, let resText, let errMsgs, let apiStatus, let tokens):
                if let soData { resultStructuredData = soData }
                if let resText, !resText.isEmpty { resultText = resText }
                if let tokens, tokens > 0 { inputTokens = tokens }
                if isError {
                    let mapped = ClaudeCodeStreamProtocol.mapErrorToProviderError(
                        errorCode: nil, resultText: resText, errorMessages: errMsgs, apiErrorStatus: apiStatus
                    )
                    if mapped == .authRequired { clearPreflightCache(ifGenerationMatches: startGen) }
                    await proc.terminate(graceSeconds: 0.25)
                    let finalError = pendingAPIError ?? mapped
                    if sawSyntheticInitModel && finalError != .authRequired {
                        clearPreflightCache(ifGenerationMatches: startGen)
                        throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                    }
                    throw finalError
                }

            case .ignored:
                continue
            }
        }

        if abortToken.isAborted || Task.isCancelled {
            await proc.terminate(graceSeconds: 0.25)
            throw ProviderError.cancelled
        }
        if let startGen, startGen != invalidationGeneration {
            await proc.terminate(graceSeconds: 0.25)
            throw ProviderError.authRequired
        }

        let exitCode = await proc.waitForExit()
        if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
        if let startGen, startGen != invalidationGeneration { throw ProviderError.authRequired }
        if let pendingAPIError {
            if sawSyntheticInitModel && pendingAPIError != .authRequired {
                clearPreflightCache(ifGenerationMatches: startGen)
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            throw pendingAPIError
        }
        guard sawValidInit else {
            clearPreflightCache(ifGenerationMatches: startGen)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        if exitCode != 0 {
            let mapped = ClaudeCodeStreamProtocol.mapErrorToProviderError(
                errorCode: nil, resultText: proc.stderrSnapshot(), errorMessages: [], apiErrorStatus: nil
            )
            if mapped == .authRequired {
                clearPreflightCache(ifGenerationMatches: startGen)
                throw mapped
            }
            if sawSyntheticInitModel {
                clearPreflightCache(ifGenerationMatches: startGen)
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            throw mapped
        }
        if sawSyntheticInitModel {
            clearPreflightCache(ifGenerationMatches: startGen)
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }

        let candidateData = resultStructuredData ?? assistantStructuredData
        let decision: StepDecision
        if let candidateData, let rawString = String(data: candidateData, encoding: .utf8) {
            decision = try StepDecisionJSONCodec.decodeValidatedStepDecision(
                from: rawString, knownCandidateIDs: knownCandidateIDs
            )
        } else if !partialJSONBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decision = try StepDecisionJSONCodec.decodeValidatedStepDecision(
                from: partialJSONBuffer, knownCandidateIDs: knownCandidateIDs
            )
        } else if let text = resultText ?? assistantText {
            decision = try StepDecisionJSONCodec.decodeValidatedStepDecision(
                from: text, knownCandidateIDs: knownCandidateIDs
            )
        } else {
            throw ProviderError.invalidStructuredOutput("Claude Code CLI completed without StepDecision JSON.")
        }
        return (decision, inputTokens)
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
