import Foundation
import SkydiveCore

public enum GeminiAuthMode: Sendable, Equatable, Hashable, Codable {
    case aiStudioAPIKey
    case vertexAIADC(projectID: String, location: String)
}

public actor GeminiVertexBackend: ModelBackend, AbortAwareReadinessProbing, TurnScopedProvenanceProviding {
    public static let aiStudioOrigin = CanonicalOrigin(scheme: "https", host: "generativelanguage.googleapis.com", port: 443)

    public nonisolated let id: BackendID
    public nonisolated let latencyClass: BackendLatencyClass = .classADirectAPI
    public nonisolated let authMode: GeminiAuthMode
    public nonisolated let speedTier: ModelSpeedTier

    private let configuration: EndpointConfiguration
    private let transport: any HTTPTransport
    private let apiKeyProvider: @Sendable () async throws -> String?
    private let adcClient: GoogleADCAuthClient?
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private var activeTurn: (token: UInt64, task: Task<Void, Never>)?
    private var latestTurnToken: UInt64 = 0
    private var cachedReadinessADCDisclosure: VertexADCStatusSummary?
    private var latestTurnADCDisclosure: VertexADCStatusSummary?
    private var activeTurnADCDisclosure: (token: UInt64, disclosure: VertexADCStatusSummary)?
    private var turnADCDisclosuresByTurnID: [UUID: VertexADCStatusSummary] = [:]
    private var turnADCDisclosureOrder: [UUID] = []
    private func recordTurnDisclosure(_ summary: VertexADCStatusSummary, turnID: UUID, turnToken: UInt64) {
        activeTurnADCDisclosure = (token: turnToken, disclosure: summary); latestTurnADCDisclosure = summary
        turnADCDisclosuresByTurnID[turnID] = summary; turnADCDisclosureOrder.removeAll { $0 == turnID }; turnADCDisclosureOrder.append(turnID)
        while turnADCDisclosureOrder.count > 8 { turnADCDisclosuresByTurnID.removeValue(forKey: turnADCDisclosureOrder.removeFirst()) }
    }
    private var onWaitingForPriorTurnForTesting: (@Sendable (UInt64) -> Void)?
    func setOnWaitingForPriorTurnForTesting(_ handler: (@Sendable (UInt64) -> Void)?) { onWaitingForPriorTurnForTesting = handler }

    public init(
        configuration: EndpointConfiguration, authMode: GeminiAuthMode, backendID: BackendID? = nil,
        speedTier: ModelSpeedTier = .standard, transport: (any HTTPTransport)? = nil,
        apiKeyProvider: @escaping @Sendable () async throws -> String? = { nil }, adcClient: GoogleADCAuthClient? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = backendID ?? .geminiVertex(endpointID: configuration.id); self.authMode = authMode; self.speedTier = speedTier
        self.configuration = configuration
        self.transport = transport ?? URLSessionHTTPTransport(pinnedOrigin: Self.resolveOrigin(authMode: authMode, configuration: configuration))
        self.apiKeyProvider = apiKeyProvider
        switch authMode {
        case .aiStudioAPIKey: self.adcClient = nil
        case .vertexAIADC: self.adcClient = adcClient ?? GoogleADCAuthClient(transport: transport, sleep: sleep, now: now)
        }
        self.sleep = sleep; self.now = now
    }

    public init(
        configuration: EndpointConfiguration, authMode: GeminiAuthMode, secretStore: KeychainSecretStore,
        backendID: BackendID? = nil, speedTier: ModelSpeedTier = .standard, transport: (any HTTPTransport)? = nil,
        adcClient: GoogleADCAuthClient? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let pinnedOrigin = Self.resolveOrigin(authMode: authMode, configuration: configuration)
        self.init(
            configuration: configuration, authMode: authMode, backendID: backendID, speedTier: speedTier, transport: transport,
            apiKeyProvider: {
                guard case .aiStudioAPIKey = authMode, let pinnedOrigin else { return nil }
                return try await secretStore.loadAPIKey(for: pinnedOrigin)
            },
            adcClient: adcClient, sleep: sleep, now: now
        )
    }

    // MARK: - Origin, URL & Schema Conversion

    public static func resolveOrigin(authMode: GeminiAuthMode, configuration: EndpointConfiguration) -> CanonicalOrigin? {
        let trimmed = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        switch authMode {
        case .aiStudioAPIKey:
            return trimmed.isEmpty ? aiStudioOrigin : configuration.canonicalOrigin.flatMap { $0.scheme == "https" ? $0 : nil }
        case .vertexAIADC(_, let location):
            let cleanLoc = location.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidVertexLocation(cleanLoc) else { return nil }
            let host = (cleanLoc == "global") ? "aiplatform.googleapis.com" : "\(cleanLoc)-aiplatform.googleapis.com"
            let derived = CanonicalOrigin(scheme: "https", host: host, port: 443)
            if !trimmed.isEmpty {
                guard let c = URLComponents(string: trimmed),
                      c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
                      let configuredOrigin = configuration.canonicalOrigin,
                      configuredOrigin == derived else { return nil }
            }
            return derived
        }
    }

    public static func resolveStreamURL(authMode: GeminiAuthMode, configuration: EndpointConfiguration) -> URL? {
        guard let origin = resolveOrigin(authMode: authMode, configuration: configuration) else { return nil }
        let trimmedBase = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty, let c = URLComponents(string: trimmedBase),
           c.user != nil || c.password != nil || c.query != nil || c.fragment != nil { return nil }

        let rawModel = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = rawModel.hasPrefix("models/") ? String(rawModel.dropFirst(7)) : rawModel
        guard isSafeModelID(modelID) else { return nil }
        let omitPort = (origin.scheme == "https" && origin.port == 443) || (origin.scheme == "http" && origin.port == 80)
        let originBase = omitPort ? "\(origin.scheme)://\(origin.host)" : "\(origin.scheme)://\(origin.host):\(origin.port)"

        switch authMode {
        case .aiStudioAPIKey:
            return URL(string: "\(originBase)/v1beta/models/\(modelID):streamGenerateContent?alt=sse")
        case .vertexAIADC(let projectID, let location):
            let cleanProject = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanLocation = location.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSafeIdentifier(cleanProject), isValidVertexLocation(cleanLocation) else { return nil }
            return URL(string: "\(originBase)/v1/projects/\(cleanProject)/locations/\(cleanLocation)/publishers/google/models/\(modelID):streamGenerateContent?alt=sse")
        }
    }

    public static func makeGeminiResponseSchema(from schema: [String: Any] = StepDecisionJSONCodec.schemaObject()) -> [String: Any] {
        convertSchemaNode(schema)
    }

    private static func convertSchemaNode(_ node: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        var isNullable = false

        if let rawTypeArray = node["type"] as? [String] {
            let nonNull = rawTypeArray.filter { $0.lowercased() != "null" }
            if nonNull.count < rawTypeArray.count { isNullable = true }
            if let primary = nonNull.first { result["type"] = primary.uppercased() }
        } else if let rawType = node["type"] as? String {
            let lower = rawType.lowercased()
            if lower == "null" { return ["type": "STRING", "nullable": true] }
            result["type"] = lower.uppercased()
        }

        if let anyOf = node["anyOf"] as? [[String: Any]] {
            var nonNullBranches: [[String: Any]] = []
            for branch in anyOf {
                if (branch["type"] as? String)?.lowercased() == "null" { isNullable = true }
                else { nonNullBranches.append(convertSchemaNode(branch)) }
            }
            if nonNullBranches.count == 1, let single = nonNullBranches.first {
                for (k, v) in single { result[k] = v }
            } else if nonNullBranches.count > 1 {
                result["anyOf"] = nonNullBranches
            }
        }

        if let properties = node["properties"] as? [String: [String: Any]] {
            var mapped: [String: Any] = [:]
            for (k, v) in properties { mapped[k] = convertSchemaNode(v) }
            result["properties"] = mapped
        }
        if let items = node["items"] as? [String: Any] { result["items"] = convertSchemaNode(items) }
        if let required = node["required"] as? [String] { result["required"] = required }
        if let enumValues = node["enum"] as? [Any] { result["enum"] = enumValues }
        if let description = node["description"] as? String { result["description"] = description }
        if isNullable || (node["nullable"] as? Bool) == true { result["nullable"] = true }
        return result
    }

    // MARK: - ModelBackend

    public static func isValidVertexProjectID(_ raw: String) -> Bool { isSafeIdentifier(raw.trimmingCharacters(in: .whitespacesAndNewlines)) }
    public func vertexADCStatusSummary() async throws -> VertexADCStatusSummary? {
        guard case .vertexAIADC(let projectID, let location) = authMode, let adcClient else { return nil }
        guard Self.resolveOrigin(authMode: authMode, configuration: configuration) != nil else { throw ProviderError.networkError("Invalid Vertex AI endpoint URL or location.") }
        let summary = try await adcClient.inspectStatus(projectID: projectID, location: location); cachedReadinessADCDisclosure = summary; return summary
    }
    public func probeReadiness() async -> BackendReadiness { await probeReadiness(abortToken: .never) }
    public func probeReadiness(abortToken: AbortToken) async -> BackendReadiness {
        if abortToken.isAborted || Task.isCancelled { return .networkError("Readiness probe cancelled.") }
        guard Self.resolveOrigin(authMode: authMode, configuration: configuration) != nil, Self.resolveStreamURL(authMode: authMode, configuration: configuration) != nil else { return .networkError("Invalid Gemini/Vertex endpoint URL or identifier.") }
        guard !configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unavailable(.runtimeMissingOrInvalid) }
        switch authMode {
        case .aiStudioAPIKey:
            guard let key = try? await resolveNormalizedAPIKey(), !key.isEmpty else { return .authRequired }; return .ready
        case .vertexAIADC(let projectID, let location):
            guard let adcClient else { return .authRequired }
            if abortToken.isAborted || Task.isCancelled { return .networkError("Readiness probe cancelled.") }
            let preProbeTurnToken = latestTurnToken
            do {
                cachedReadinessADCDisclosure = try await adcClient.inspectStatus(projectID: projectID, location: location, abortToken: abortToken)
                if activeTurn == nil && latestTurnToken == preProbeTurnToken { latestTurnADCDisclosure = nil }; return .ready
            } catch ProviderError.cancelled, is CancellationError { return .networkError("Readiness probe cancelled.") }
            catch { cachedReadinessADCDisclosure = nil; if activeTurn == nil && latestTurnToken == preProbeTurnToken { latestTurnADCDisclosure = nil }; return .authRequired }
        }
    }

    public func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true, acceptsStillImages: configuration.effectiveAcceptsStillImages,
            acceptsLiveAudio: false, acceptsLiveVideo: false,
            supportsModelSpeedTiers: ModelSpeedTier.allCases.map(\.displayName),
            structuredOutput: (configuration.structuredJSONOverride != false) ? .jsonSchema : .promptValidatedJSON, supportsStreaming: true,
            contextWindowTokens: 1_000_000, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false
        )
    }

    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        buildProvenanceBadge(disclosure: activeTurnADCDisclosure?.disclosure ?? latestTurnADCDisclosure ?? cachedReadinessADCDisclosure, activeCustomRuleCount: activeCustomRuleCount, imageAttached: imageAttached)
    }

    public func provenance(forTurnID turnID: UUID, activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        buildProvenanceBadge(disclosure: turnADCDisclosuresByTurnID[turnID] ?? activeTurnADCDisclosure?.disclosure ?? latestTurnADCDisclosure ?? cachedReadinessADCDisclosure, activeCustomRuleCount: activeCustomRuleCount, imageAttached: imageAttached)
    }

    private func buildProvenanceBadge(disclosure: VertexADCStatusSummary?, activeCustomRuleCount: Int, imageAttached: Bool) -> ProvenanceBadge {
        var modalities: Set<TransmittedModality> = [.systemPrompt, .userTranscript, .axOcrCandidates]
        if activeCustomRuleCount > 0 { modalities.insert(.customInstructions) }
        if imageAttached && configuration.effectiveAcceptsStillImages { modalities.insert(.stillImageROI) }
        let origin = Self.resolveOrigin(authMode: authMode, configuration: configuration) ?? Self.aiStudioOrigin
        let trimmedModel = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelDisplay = trimmedModel.isEmpty ? "gemini" : trimmedModel
        let brainLabel: String; let payerLabel: String
        switch authMode {
        case .aiStudioAPIKey:
            brainLabel = "Gemini AI Studio (\(modelDisplay)) -> \(origin.host)"; payerLabel = "User API Key"
        case .vertexAIADC(let projectID, let location):
            brainLabel = "Vertex AI (\(projectID)/\(location)) (\(modelDisplay)) -> \(origin.host)"
            payerLabel = disclosure?.billingProjectNotice ?? "GCP Billing (\(projectID))"
        }
        return ProvenanceBadge(
            brainLabel: brainLabel, payerLabel: payerLabel, transmittedModalities: modalities,
            transmitsExternally: true, activeCustomRuleCount: activeCustomRuleCount,
            motorEnvironmentLabel: ProvenanceBadge.defaultMotorEnvironmentLabel,
            vertexADCDisclosure: disclosure, sourceEndpointID: configuration.id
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
        while let entry = activeTurn, entry.token <= cancelThroughToken {
            entry.task.cancel()
            await entry.task.value
            if activeTurn?.token == entry.token { activeTurn = nil }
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
            if activeTurn?.token == prior.token { activeTurn = nil }
            if myToken != latestTurnToken || abortToken.isAborted || Task.isCancelled {
                continuation.finish(throwing: ProviderError.cancelled)
                return
            }
        }
        if myToken != latestTurnToken || abortToken.isAborted || Task.isCancelled {
            continuation.finish(throwing: ProviderError.cancelled)
            return
        }

        let worker = Task { [self] in
            do {
                try abortToken.throwIfAborted()
                try Task.checkCancellation()
                guard let pinnedOrigin = Self.resolveOrigin(authMode: self.authMode, configuration: self.configuration),
                      let streamURL = Self.resolveStreamURL(authMode: self.authMode, configuration: self.configuration) else {
                    throw ProviderError.networkError("Invalid Gemini/Vertex endpoint URL.")
                }

                let rendered = PromptRenderer.render(
                    payload: request.payload, includeSchemaGuidance: true, activeLanguageCode: request.activeLanguageCode
                )
                let body = try Self.makeGenerateContentRequestBody(
                    rendered: rendered, request: request,
                    acceptsStillImages: self.configuration.effectiveAcceptsStillImages, speedTier: self.speedTier,
                    useResponseSchema: self.configuration.structuredJSONOverride != false
                )

                var urlRequest = URLRequest(url: streamURL)
                urlRequest.httpMethod = "POST"
                urlRequest.httpBody = body
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                var bearerToken: String?
                var redactedSecrets: [String] = []
                switch self.authMode {
                case .aiStudioAPIKey:
                    guard let apiKey = try await self.resolveNormalizedAPIKey(), !apiKey.isEmpty else {
                        throw ProviderError.authRequired
                    }
                    urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
                    redactedSecrets.append(apiKey)
                case .vertexAIADC(let projectID, let location):
                    guard let adcClient = self.adcClient else { throw ProviderError.authRequired }
                    let token = try await adcClient.resolveAccessToken(abortToken: abortToken)
                    bearerToken = token.accessToken; redactedSecrets.append(token.accessToken)
                    if let quotaProject = token.quotaProjectID, !quotaProject.isEmpty { urlRequest.setValue(quotaProject, forHTTPHeaderField: "x-goog-user-project") }
                    try abortToken.throwIfAborted(); try Task.checkCancellation()
                    recordTurnDisclosure(GoogleADCAuthClient.makeStatusSummary(from: token, projectID: projectID, location: location), turnID: request.turnID, turnToken: myToken)
                }

                let httpClient = OriginPinnedHTTPClient(
                    pinnedOrigin: pinnedOrigin, transport: self.transport,
                    sleep: self.sleep, now: self.now, redactedSecrets: redactedSecrets
                )
                let streamResponse = try await httpClient.stream(
                    urlRequest, bearerToken: bearerToken, additionalRedactedSecrets: redactedSecrets,
                    passThroughClientErrors: [400, 503], abortToken: abortToken
                )
                if !(200...299).contains(streamResponse.statusCode) {
                    let errorBody = await Self.drainChunks(streamResponse.chunks)
                    let retryAfter = Self.parseRetryAfterSeconds(streamResponse.headerValue(for: "Retry-After"), now: self.now())
                    throw Self.mapErrorPayload(statusCode: streamResponse.statusCode, body: errorBody, retryAfterSeconds: retryAfter, secrets: redactedSecrets)
                }

                let parsed = try await Self.consumeSSEStream(
                    chunks: streamResponse.chunks, secrets: redactedSecrets, abortToken: abortToken,
                    onPreviewDelta: { delta in continuation.yield(.replyPreviewDelta(delta)) }
                )
                try abortToken.throwIfAborted()
                try Task.checkCancellation()

                let knownIDs = Set(request.payload.candidates.map(\.id))
                let decision = try StepDecisionJSONCodec.decodeValidatedStepDecision(from: parsed.textBuffer, knownCandidateIDs: knownIDs)
                let fallbackTokens = await self.countTokens(for: request.payload)
                let promptTokens = parsed.reportedPromptTokens > 0 ? parsed.reportedPromptTokens : fallbackTokens
                continuation.yield(.completed(decision, promptTokens: promptTokens))
                continuation.finish()
            } catch let providerError as ProviderError {
                continuation.finish(throwing: (abortToken.isAborted || Task.isCancelled) ? ProviderError.cancelled : providerError)
            } catch is CancellationError {
                continuation.finish(throwing: ProviderError.cancelled)
            } catch {
                let err: ProviderError = (abortToken.isAborted || Task.isCancelled) ? .cancelled : .networkError(String(describing: error))
                continuation.finish(throwing: err)
            }
        }

        activeTurn = (token: myToken, task: worker)
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        if activeTurn?.token == myToken { activeTurn = nil }
        if activeTurnADCDisclosure?.token == myToken { activeTurnADCDisclosure = nil }
    }

    private func resolveNormalizedAPIKey() async throws -> String? {
        guard let trimmed = try await apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: - Request & SSE Helpers

    static func makeGenerateContentRequestBody(
        rendered: RenderedPrompt,
        request: DecisionRequest,
        acceptsStillImages: Bool,
        speedTier: ModelSpeedTier,
        useResponseSchema: Bool = true
    ) throws -> Data {
        var userParts: [[String: Any]] = [["text": rendered.dynamicObservationSection]]
        if acceptsStillImages, let png = request.payload.roiImagePNG, !png.isEmpty {
            userParts.append(["inlineData": ["mimeType": "image/png", "data": png.base64EncodedString()]])
        }
        var genConfig: [String: Any] = ["maxOutputTokens": max(64, request.maxResponseTokens), "thinkingConfig": ["thinkingBudget": (speedTier == .fastest) ? 0 : 1_024]]
        if useResponseSchema { genConfig["responseMimeType"] = "application/json"; genConfig["responseSchema"] = Self.makeGeminiResponseSchema() }
        let payload: [String: Any] = ["systemInstruction": ["parts": [["text": rendered.stablePrefix]]], "contents": [["role": "user", "parts": userParts]], "generationConfig": genConfig]
        do { return try JSONSerialization.data(withJSONObject: payload, options: []) }
        catch { throw ProviderError.networkError("Failed to encode Gemini generateContent request body.") }
    }

    private struct ParsedSSE: Sendable {
        var textBuffer = ""
        var emittedPreview = ""
        var reportedPromptTokens = 0
        var sawCandidate = false
        var expectedCandidateIndex: Int?
        var terminalFinishReason: String?
    }

    private static func consumeSSEStream(
        chunks: AsyncThrowingStream<Data, Error>,
        secrets: [String],
        abortToken: AbortToken,
        onPreviewDelta: @Sendable (String) -> Void
    ) async throws -> ParsedSSE {
        var state = ParsedSSE()
        var pendingData = Data()
        var dataLines: [String] = []

        func processLine(_ rawLine: String) throws {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.isEmpty {
                try dispatchFrame(dataLines: dataLines, state: &state, secrets: secrets, onPreviewDelta: onPreviewDelta)
                dataLines.removeAll(keepingCapacity: true)
            } else if line.hasPrefix("data:") {
                let value = String(line.dropFirst(5))
                dataLines.append(value.hasPrefix(" ") ? String(value.dropFirst()) : value)
            }
        }

        for try await chunk in chunks {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()
            pendingData.append(chunk)
            while let nl = pendingData.firstIndex(of: 0x0A) {
                let lineData = Data(pendingData[..<nl]); pendingData.removeSubrange(...nl)
                if let line = String(data: lineData, encoding: .utf8) { try processLine(line) }
                else { throw ProviderError.invalidStructuredOutput("Invalid UTF-8 in Gemini SSE stream.") }
            }
        }
        if !pendingData.isEmpty {
            guard let trailing = String(data: pendingData, encoding: .utf8) else {
                throw ProviderError.invalidStructuredOutput("Invalid trailing UTF-8 in Gemini SSE stream.")
            }
            try processLine(trailing)
        }
        try dispatchFrame(dataLines: dataLines, state: &state, secrets: secrets, onPreviewDelta: onPreviewDelta)
        guard state.sawCandidate else {
            throw ProviderError.invalidStructuredOutput("Gemini stream returned no candidates.")
        }
        guard state.terminalFinishReason == "STOP" else {
            throw ProviderError.invalidStructuredOutput("Gemini stream missing terminal finishReason 'STOP'.")
        }
        return state
    }

    private static func dispatchFrame(
        dataLines: [String],
        state: inout ParsedSSE,
        secrets: [String],
        onPreviewDelta: @Sendable (String) -> Void
    ) throws {
        guard !dataLines.isEmpty else { return }
        let raw = dataLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw != "[DONE]" else { return }
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.invalidStructuredOutput("Malformed Gemini SSE JSON frame.")
        }

        if let errorObj = object["error"] as? [String: Any] {
            let code = (errorObj["code"] as? Int) ?? 0
            let status = (errorObj["status"] as? String)?.uppercased() ?? ""
            let msg = (errorObj["message"] as? String) ?? "Gemini stream error."
            throw classifyError(code: code, status: status, message: msg, retryAfterSeconds: nil, secrets: secrets)
        }
        if let blockReason = (object["promptFeedback"] as? [String: Any])?["blockReason"] as? String, !blockReason.isEmpty {
            throw ProviderError.invalidStructuredOutput("Gemini prompt blocked: \(blockReason).")
        }
        if let promptTokens = (object["usageMetadata"] as? [String: Any])?["promptTokenCount"] as? Int,
           promptTokens > state.reportedPromptTokens {
            state.reportedPromptTokens = promptTokens
        }
        if let rawCandidates = object["candidates"] {
            guard let candidates = rawCandidates as? [[String: Any]], candidates.count == 1 else {
                throw ProviderError.invalidStructuredOutput("Gemini stream must contain exactly one candidate.")
            }
            let candidate = candidates[0]
            let candidateIndex: Int
            if let rawIndex = candidate["index"], !(rawIndex is NSNull) {
                guard CFGetTypeID(rawIndex as AnyObject) != CFBooleanGetTypeID(),
                      let parsed = rawIndex as? Int, parsed >= 0 else {
                    throw ProviderError.invalidStructuredOutput("Gemini stream contained invalid candidate index.")
                }
                candidateIndex = parsed
            } else {
                candidateIndex = 0
            }
            if let expected = state.expectedCandidateIndex {
                guard candidateIndex == expected else {
                    throw ProviderError.invalidStructuredOutput("Gemini stream candidate index changed from \(expected) to \(candidateIndex).")
                }
            } else {
                state.expectedCandidateIndex = candidateIndex
            }
            state.sawCandidate = true
            if let content = candidate["content"] as? [String: Any],
               let rawParts = content["parts"], !(rawParts is NSNull) {
                guard let parts = rawParts as? [[String: Any]] else {
                    throw ProviderError.invalidStructuredOutput("Gemini stream contained invalid candidate parts.")
                }
                if state.terminalFinishReason != nil, !parts.isEmpty {
                    throw ProviderError.invalidStructuredOutput("Gemini stream emitted candidate parts after terminal finishReason.")
                }
                for part in parts {
                    if let text = part["text"] as? String, !text.isEmpty {
                        state.textBuffer.append(text)
                        StepDecisionJSONCodec.emitIncrementalReplyPreview(from: state.textBuffer, emittedSoFar: &state.emittedPreview, onPreviewDelta: onPreviewDelta)
                    }
                }
            }
            if let rawReason = candidate["finishReason"], !(rawReason is NSNull) {
                guard state.terminalFinishReason == nil else {
                    throw ProviderError.invalidStructuredOutput("Gemini stream emitted duplicate finishReason after terminal STOP.")
                }
                guard let reasonStr = (rawReason as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                      !reasonStr.isEmpty else {
                    throw ProviderError.invalidStructuredOutput("Gemini stream contained invalid finishReason.")
                }
                state.terminalFinishReason = reasonStr
                if reasonStr != "STOP" {
                    throw ProviderError.invalidStructuredOutput("Gemini stream ended with non-STOP finishReason '\(reasonStr)'.")
                }
            }
        }
    }

    private static func mapErrorPayload(statusCode: Int, body: Data, retryAfterSeconds: TimeInterval?, secrets: [String]) -> ProviderError {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let errorObj = object["error"] as? [String: Any] {
            let effectiveCode = (statusCode >= 500) ? statusCode : ((errorObj["code"] as? Int) ?? statusCode)
            return classifyError(
                code: effectiveCode,
                status: (errorObj["status"] as? String)?.uppercased() ?? "",
                message: (errorObj["message"] as? String) ?? "HTTP \(statusCode)",
                retryAfterSeconds: retryAfterSeconds, secrets: secrets
            )
        }
        return classifyError(code: statusCode, status: "", message: String(data: body.prefix(512), encoding: .utf8) ?? "HTTP \(statusCode)", retryAfterSeconds: retryAfterSeconds, secrets: secrets)
    }

    private static func classifyError(code: Int, status: String, message: String, retryAfterSeconds: TimeInterval?, secrets: [String]) -> ProviderError {
        if code == 429 || status == "RESOURCE_EXHAUSTED" || message.uppercased().contains("RESOURCE_EXHAUSTED") {
            return .quotaOrRateLimited(retryAfterSeconds: retryAfterSeconds)
        }
        if code == 401 || code == 403 || status == "UNAUTHENTICATED" || status == "PERMISSION_DENIED" { return .authRequired }
        let redacted = OriginPinnedHTTPClient.redactCredentials(in: message, secrets: secrets)
        let prefixed = redacted.lowercased().contains("http \(code)") ? redacted : "HTTP \(code): \(redacted)"
        return .networkError(prefixed)
    }

    private static func drainChunks(_ chunks: AsyncThrowingStream<Data, Error>) async -> Data {
        var collected = Data()
        do {
            for try await chunk in chunks {
                let remaining = max(0, 8_192 - collected.count)
                if remaining > 0 { collected.append(chunk.prefix(remaining)) }
                if collected.count >= 8_192 { break }
            }
        } catch {}
        return collected
    }

    private static func parseRetryAfterSeconds(_ rawHeader: String?, now: Date) -> TimeInterval? {
        guard let trimmed = rawHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed), seconds.isFinite { return seconds >= 0 ? min(seconds, Double(Int32.max)) : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: trimmed).map { min(max(0, $0.timeIntervalSince(now)), Double(Int32.max)) }
    }

    private static func isValidVertexLocation(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && value.unicodeScalars.allSatisfy {
            ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57) || $0 == "-"
        }
    }

    private static func isSafeIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && value.unicodeScalars.allSatisfy {
            ($0.value >= 97 && $0.value <= 122) || ($0.value >= 65 && $0.value <= 90) || ($0.value >= 48 && $0.value <= 57) || $0 == "-"
        }
    }

    private static func isSafeModelID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && !value.contains("..") && value.unicodeScalars.allSatisfy {
            ($0.value >= 97 && $0.value <= 122) || ($0.value >= 65 && $0.value <= 90) || ($0.value >= 48 && $0.value <= 57) || $0 == "-" || $0 == "_" || $0 == "."
        }
    }
}
