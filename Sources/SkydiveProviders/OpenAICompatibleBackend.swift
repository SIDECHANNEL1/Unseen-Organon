import CoreGraphics
import Foundation
import SkydiveCore

private struct OllamaGateEnforcingTransport: HTTPTransport, Sendable {
    let base: any HTTPTransport
    let checkGate: @Sendable () async throws -> Void

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        try await checkGate()
        return try await base.send(request)
    }

    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        try await checkGate()
        return try await base.stream(request)
    }
}

public actor OpenAICompatibleBackend: ModelBackend, OllamaLocalitySynchronizing {
    public nonisolated let id: BackendID
    public nonisolated let latencyClass: BackendLatencyClass

    private let configuration: EndpointConfiguration
    private let transport: any HTTPTransport
    private let apiKeyProvider: @Sendable () async throws -> String?
    private let requiresAPIKey: Bool
    private var ollamaLocalityStatus: OllamaLocalityStatus?
    private var latestSynchronizedOllamaLocalitySequence: UInt64 = 0
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    private var prefersToolCallFallbackOnChatCompletions = false
    private var activeTurnTask: Task<Void, Never>?

    public init(
        configuration: EndpointConfiguration,
        transport: (any HTTPTransport)? = nil,
        apiKeyProvider: @escaping @Sendable () async throws -> String? = { nil },
        requiresAPIKey: Bool = false,
        ollamaLocalityStatus: OllamaLocalityStatus? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            if seconds > 0 {
                try await Task.sleep(for: .seconds(seconds))
            }
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = .openAICompatible(endpointID: configuration.id)
        let transmitsExt = Self.computeTransmitsExternally(
            configuration: configuration,
            ollamaLocalityStatus: ollamaLocalityStatus
        )
        self.latencyClass = transmitsExt ? .classADirectAPI : .classBLocalOrFM
        self.configuration = configuration
        self.transport = transport ?? URLSessionHTTPTransport(pinnedOrigin: configuration.canonicalOrigin)
        self.apiKeyProvider = apiKeyProvider
        self.requiresAPIKey = requiresAPIKey
        self.ollamaLocalityStatus = ollamaLocalityStatus
        self.sleep = sleep
        self.now = now
    }

    public init(
        configuration: EndpointConfiguration,
        secretStore: KeychainSecretStore,
        transport: (any HTTPTransport)? = nil,
        requiresAPIKey: Bool = false,
        ollamaLocalityStatus: OllamaLocalityStatus? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            if seconds > 0 {
                try await Task.sleep(for: .seconds(seconds))
            }
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let origin = configuration.canonicalOrigin
        self.init(
            configuration: configuration,
            transport: transport,
            apiKeyProvider: {
                guard let origin else {
                    return nil
                }
                return try await secretStore.loadAPIKey(for: origin)
            },
            requiresAPIKey: requiresAPIKey,
            ollamaLocalityStatus: ollamaLocalityStatus,
            sleep: sleep,
            now: now
        )
    }

    public func ollamaRouteDescriptor() async -> OllamaRouteDescriptor? {
        OllamaRouteDescriptor(endpoint: configuration)
    }

    public func currentOllamaLocalityStatus() async -> OllamaLocalityStatus? {
        ollamaLocalityStatus
    }

    @discardableResult
    public func synchronizeOllamaLocalityStatus(
        _ status: OllamaLocalityStatus,
        expectedRoute: OllamaRouteDescriptor,
        observationSequence: UInt64
    ) async -> Bool {
        guard OllamaRouteDescriptor(endpoint: configuration) == expectedRoute else {
            return false
        }
        if observationSequence >= latestSynchronizedOllamaLocalitySequence {
            latestSynchronizedOllamaLocalitySequence = observationSequence
            self.ollamaLocalityStatus = status
        }
        return true
    }

    private func unacknowledgedExternalOllamaLocality() -> OllamaLocalityStatus? {
        guard configuration.preset == .ollama,
              !configuration.externalRouteAcknowledged else {
            return nil
        }
        let effectiveLocality = ollamaLocalityStatus ?? .externalUnverifiedRoute(
            reason: "Ollama route locality has not been verified locally."
        )
        return effectiveLocality.isVerifiedLocal ? nil : effectiveLocality
    }

    private func throwIfOllamaExternalRouteUnacknowledged() throws {
        if unacknowledgedExternalOllamaLocality() != nil {
            throw ProviderError.networkError(
                "External or unverified Ollama route requires explicit user acknowledgement."
            )
        }
    }

    public func probeReadiness() async -> BackendReadiness {
        guard configuration.canonicalOrigin != nil,
              Self.resolveEndpointURL(
                  baseURLString: configuration.baseURLString,
                  apiStyle: configuration.apiStyle
              ) != nil else {
            return .networkError("Invalid endpoint base URL.")
        }

        let trimmedModel = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            return .unavailable(.runtimeMissingOrInvalid)
        }

        if let unacknowledgedLocality = unacknowledgedExternalOllamaLocality() {
            return .requiresExternalRouteAcknowledgement(unacknowledgedLocality)
        }

        if requiresAPIKey {
            let key: String?
            do {
                key = try await apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                if let unacknowledgedLocality = unacknowledgedExternalOllamaLocality() {
                    return .requiresExternalRouteAcknowledgement(unacknowledgedLocality)
                }
                return .authRequired
            }
            if let unacknowledgedLocality = unacknowledgedExternalOllamaLocality() {
                return .requiresExternalRouteAcknowledgement(unacknowledgedLocality)
            }
            if key == nil || key?.isEmpty == true {
                return .authRequired
            }
        }

        return .ready
    }

    public func capabilities() async -> CapabilityDescriptor {
        let structuredMode = effectiveStructuredOutputMode()
        return CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: configuration.effectiveAcceptsStillImages,
            acceptsLiveAudio: false,
            acceptsLiveVideo: false,
            supportsModelSpeedTiers: [],
            structuredOutput: structuredMode,
            supportsStreaming: true,
            contextWindowTokens: nil,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        let transmitsExt = Self.computeTransmitsExternally(
            configuration: configuration,
            ollamaLocalityStatus: ollamaLocalityStatus
        )

        var modalities: Set<TransmittedModality> = [
            .systemPrompt,
            .userTranscript,
            .axOcrCandidates
        ]
        if activeCustomRuleCount > 0 {
            modalities.insert(.customInstructions)
        }
        if imageAttached && configuration.effectiveAcceptsStillImages {
            modalities.insert(.stillImageROI)
        }

        let destinationLabel: String
        if let origin = configuration.canonicalOrigin {
            let omitPort = (origin.scheme == "https" && origin.port == 443)
                || (origin.scheme == "http" && origin.port == 80)
            destinationLabel = omitPort ? origin.host : "\(origin.host):\(origin.port)"
        } else {
            destinationLabel = "unconfigured-origin"
        }

        let shortName: String
        switch configuration.preset {
        case .lmStudio:
            shortName = "LM Studio"
        case .ollama:
            shortName = "Ollama"
        case .mlxLM:
            shortName = "MLX LM"
        case .codexCLI:
            shortName = "Codex CLI"
        case .claudeCodeCLI:
            shortName = "Claude Code CLI"
        case .anthropicAPI:
            shortName = "Anthropic API"
        case .geminiAPI:
            shortName = "Gemini API"
        case .geminiVertexADC:
            shortName = "Vertex AI (ADC)"
        case .openCodeCLI:
            shortName = "OpenCode"
        case .openAICompatibleCustom, .appleFoundationModels:
            let trimmedDisplay = configuration.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            shortName = trimmedDisplay.isEmpty ? "OpenAI-Compatible" : trimmedDisplay
        }

        let hopWarning: String?
        if configuration.preset == .ollama {
            let effectiveLocality = ollamaLocalityStatus ?? .externalUnverifiedRoute(
                reason: "Ollama route locality has not been verified locally."
            )
            hopWarning = effectiveLocality.isVerifiedLocal ? nil : effectiveLocality.badgeLabel
        } else if let locality = ollamaLocalityStatus, !locality.isVerifiedLocal {
            hopWarning = locality.badgeLabel
        } else {
            hopWarning = nil
        }

        return ProvenanceBadge(
            brainLabel: "\(shortName) -> \(destinationLabel)",
            payerLabel: transmitsExt ? "User API Key" : "Local Hardware",
            transmittedModalities: modalities,
            transmitsExternally: transmitsExt,
            activeCustomRuleCount: activeCustomRuleCount,
            externalHopWarning: hopWarning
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
            let task = Task {
                await self.executeTurn(
                    request: request,
                    abortToken: abortToken,
                    continuation: continuation
                )
            }
            let cancelAbort = abortToken.onAbortCancellable {
                task.cancel()
            }
            continuation.onTermination = { _ in
                cancelAbort()
                task.cancel()
            }
        }
    }

    public func cancelActiveTurn() async {
        let task = activeTurnTask
        task?.cancel()
        await task?.value
    }

    // MARK: - Turn Execution

    private func executeTurn(
        request: DecisionRequest,
        abortToken: AbortToken,
        continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation
    ) async {
        if abortToken.isAborted || Task.isCancelled {
            continuation.finish(throwing: ProviderError.cancelled)
            return
        }

        // Cancel any prior in-flight turn on this backend instance before starting the new turn.
        if let prior = activeTurnTask {
            prior.cancel()
            await prior.value
        }

        let turnWorker = Task { [self] in
            do {
                try abortToken.throwIfAborted()
                try Task.checkCancellation()

                guard let pinnedOrigin = self.configuration.canonicalOrigin,
                      let endpointURL = Self.resolveEndpointURL(
                          baseURLString: self.configuration.baseURLString,
                          apiStyle: self.configuration.apiStyle
                      ) else {
                    throw ProviderError.networkError("Invalid OpenAI-compatible endpoint URL.")
                }

                let modelID = self.configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !modelID.isEmpty else {
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }

                try self.throwIfOllamaExternalRouteUnacknowledged()

                let resolvedKey = try await self.resolveAPIKey()
                try self.throwIfOllamaExternalRouteUnacknowledged()
                if self.requiresAPIKey && resolvedKey == nil {
                    throw ProviderError.authRequired
                }

                let gatedTransport = OllamaGateEnforcingTransport(
                    base: self.transport,
                    checkGate: { [self] in
                        try await self.throwIfOllamaExternalRouteUnacknowledged()
                    }
                )
                let httpClient = OriginPinnedHTTPClient(
                    pinnedOrigin: pinnedOrigin,
                    transport: gatedTransport,
                    sleep: self.sleep,
                    now: self.now,
                    redactedSecrets: resolvedKey.map { [$0] } ?? []
                )

                let rendered = PromptRenderer.render(
                    payload: request.payload,
                    includeSchemaGuidance: true,
                    activeLanguageCode: request.activeLanguageCode
                )

                switch self.configuration.apiStyle {
                case .responses:
                    try await self.runResponsesTurn(
                        endpointURL: endpointURL,
                        modelID: modelID,
                        bearerToken: resolvedKey,
                        rendered: rendered,
                        request: request,
                        httpClient: httpClient,
                        abortToken: abortToken,
                        continuation: continuation
                    )
                case .chatCompletions:
                    try await self.runChatCompletionsTurn(
                        endpointURL: endpointURL,
                        modelID: modelID,
                        bearerToken: resolvedKey,
                        rendered: rendered,
                        request: request,
                        httpClient: httpClient,
                        abortToken: abortToken,
                        continuation: continuation
                    )
                }
            } catch let providerError as ProviderError {
                if abortToken.isAborted || Task.isCancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                } else {
                    continuation.finish(throwing: providerError)
                }
            } catch is CancellationError {
                continuation.finish(throwing: ProviderError.cancelled)
            } catch {
                if abortToken.isAborted || Task.isCancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                } else {
                    continuation.finish(throwing: ProviderError.networkError(String(describing: error)))
                }
            }
        }

        activeTurnTask = turnWorker
        await withTaskCancellationHandler {
            await turnWorker.value
        } onCancel: {
            turnWorker.cancel()
        }
        if activeTurnTask == turnWorker {
            activeTurnTask = nil
        }
    }

    // MARK: - /v1/responses (store: false, stream: true)

    private func runResponsesTurn(
        endpointURL: URL,
        modelID: String,
        bearerToken: String?,
        rendered: RenderedPrompt,
        request: DecisionRequest,
        httpClient: OriginPinnedHTTPClient,
        abortToken: AbortToken,
        continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation
    ) async throws {
        let structuredMode = effectiveStructuredOutputMode()
        let bodyData = try Self.makeResponsesRequestBody(
            modelID: modelID,
            rendered: rendered,
            payload: request.payload,
            acceptsStillImages: configuration.effectiveAcceptsStillImages,
            maxResponseTokens: request.maxResponseTokens,
            useStrictJSONSchema: structuredMode != .promptValidatedJSON
        )

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = bodyData

        try self.throwIfOllamaExternalRouteUnacknowledged()
        let streamResponse = try await httpClient.stream(
            urlRequest,
            bearerToken: bearerToken,
            abortToken: abortToken
        )

        let (rawJSONText, usageInputTokens) = try await consumeResponsesStream(
            streamResponse.chunks,
            secrets: bearerToken.map { [$0] } ?? [],
            abortToken: abortToken,
            onPreviewDelta: { delta in
                continuation.yield(.replyPreviewDelta(delta))
            }
        )

        try abortToken.throwIfAborted()
        try Task.checkCancellation()

        let knownCandidateIDs = Set(request.payload.candidates.map(\.id))
        let decision = try Self.decodeValidatedStepDecision(
            from: rawJSONText,
            knownCandidateIDs: knownCandidateIDs
        )
        let promptTokens: Int
        if let usageInputTokens, usageInputTokens > 0 {
            promptTokens = usageInputTokens
        } else {
            promptTokens = await countTokens(for: request.payload)
        }

        continuation.yield(.completed(decision, promptTokens: promptTokens))
        continuation.finish()
    }

    // MARK: - /v1/chat/completions (json_schema + single-tool fallback on same endpoint)

    private func runChatCompletionsTurn(
        endpointURL: URL,
        modelID: String,
        bearerToken: String?,
        rendered: RenderedPrompt,
        request: DecisionRequest,
        httpClient: OriginPinnedHTTPClient,
        abortToken: AbortToken,
        continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation
    ) async throws {
        let knownCandidateIDs = Set(request.payload.candidates.map(\.id))

        for structuredAttempt in 0..<2 {
            let currentMode = effectiveStructuredOutputMode()
            let canFallbackToSingleTool = (currentMode == .jsonSchema)
                && (configuration.structuredJSONOverride == nil)

            let firstAttemptResponse = try await openChatCompletionsStream(
                endpointURL: endpointURL,
                modelID: modelID,
                bearerToken: bearerToken,
                rendered: rendered,
                payload: request.payload,
                maxResponseTokens: request.maxResponseTokens,
                structuredMode: currentMode,
                allowFormatRejectionPassthrough: canFallbackToSingleTool,
                httpClient: httpClient,
                abortToken: abortToken
            )

            let activeStreamResponse: HTTPByteStreamResponse
            if !(200...299).contains(firstAttemptResponse.statusCode) {
                // Only HTTP 400/422 format rejections on json_schema fall back to single-tool JSON on the SAME endpoint.
                guard canFallbackToSingleTool,
                      firstAttemptResponse.statusCode == 400 || firstAttemptResponse.statusCode == 422 else {
                    let errSnippet = await Self.collectStreamString(firstAttemptResponse.chunks)
                    let redacted = OriginPinnedHTTPClient.redactCredentials(
                        in: errSnippet,
                        secrets: bearerToken.map { [$0] } ?? []
                    )
                    throw ProviderError.networkError(
                        redacted.isEmpty
                            ? "HTTP \(firstAttemptResponse.statusCode)"
                            : "HTTP \(firstAttemptResponse.statusCode): \(redacted)"
                    )
                }

                prefersToolCallFallbackOnChatCompletions = true
                activeStreamResponse = try await openChatCompletionsStream(
                    endpointURL: endpointURL,
                    modelID: modelID,
                    bearerToken: bearerToken,
                    rendered: rendered,
                    payload: request.payload,
                    maxResponseTokens: request.maxResponseTokens,
                    structuredMode: .toolCallJSON,
                    allowFormatRejectionPassthrough: false,
                    httpClient: httpClient,
                    abortToken: abortToken
                )
            } else {
                activeStreamResponse = firstAttemptResponse
            }

            let (rawJSONText, usageInputTokens) = try await consumeChatCompletionsStream(
                activeStreamResponse.chunks,
                secrets: bearerToken.map { [$0] } ?? [],
                abortToken: abortToken,
                onPreviewDelta: { delta in
                    continuation.yield(.replyPreviewDelta(delta))
                }
            )

            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            let decision: StepDecision
            do {
                decision = try Self.decodeValidatedStepDecision(
                    from: rawJSONText,
                    knownCandidateIDs: knownCandidateIDs
                )
            } catch let providerError as ProviderError {
                if case .invalidStructuredOutput = providerError,
                   structuredAttempt == 0,
                   !abortToken.isAborted,
                   !Task.isCancelled {
                    continue
                }
                throw providerError
            }

            let promptTokens: Int
            if let usageInputTokens, usageInputTokens > 0 {
                promptTokens = usageInputTokens
            } else {
                promptTokens = await countTokens(for: request.payload)
            }

            continuation.yield(.completed(decision, promptTokens: promptTokens))
            continuation.finish()
            return
        }
    }

    private func openChatCompletionsStream(
        endpointURL: URL,
        modelID: String,
        bearerToken: String?,
        rendered: RenderedPrompt,
        payload: PromptPayload,
        maxResponseTokens: Int,
        structuredMode: StructuredOutputMode,
        allowFormatRejectionPassthrough: Bool,
        httpClient: OriginPinnedHTTPClient,
        abortToken: AbortToken
    ) async throws -> HTTPByteStreamResponse {
        let bodyData = try Self.makeChatCompletionsRequestBody(
            modelID: modelID,
            rendered: rendered,
            payload: payload,
            acceptsStillImages: configuration.effectiveAcceptsStillImages,
            maxResponseTokens: maxResponseTokens,
            structuredMode: structuredMode
        )

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = bodyData

        try self.throwIfOllamaExternalRouteUnacknowledged()
        return try await httpClient.stream(
            urlRequest,
            bearerToken: bearerToken,
            passThroughClientErrors: allowFormatRejectionPassthrough ? [400, 422] : [],
            abortToken: abortToken
        )
    }

    // MARK: - SSE & Non-Streaming Payload Consumers

    private func consumeResponsesStream(
        _ chunks: AsyncThrowingStream<Data, Error>,
        secrets: [String],
        abortToken: AbortToken,
        onPreviewDelta: @Sendable (String) -> Void
    ) async throws -> (jsonText: String, inputTokens: Int?) {
        var lineAccumulator = SSELineAccumulator()
        var fullRawBuffer = Data()
        var outputJSONBuffer = ""
        var emittedReplyPreview = ""
        var usageInputTokens: Int?
        var sawSSEDataEvent = false

        for try await chunk in chunks {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            fullRawBuffer.append(chunk)
            for dataPayload in lineAccumulator.append(chunk) {
                sawSSEDataEvent = true
                if dataPayload == "[DONE]" {
                    continue
                }
                try processResponsesEventJSON(
                    dataPayload,
                    secrets: secrets,
                    outputJSONBuffer: &outputJSONBuffer,
                    emittedReplyPreview: &emittedReplyPreview,
                    usageInputTokens: &usageInputTokens,
                    onPreviewDelta: onPreviewDelta
                )
            }
        }

        for dataPayload in lineAccumulator.flushRemaining() {
            sawSSEDataEvent = true
            if dataPayload == "[DONE]" {
                continue
            }
            try processResponsesEventJSON(
                dataPayload,
                secrets: secrets,
                outputJSONBuffer: &outputJSONBuffer,
                emittedReplyPreview: &emittedReplyPreview,
                usageInputTokens: &usageInputTokens,
                onPreviewDelta: onPreviewDelta
            )
        }

        if !sawSSEDataEvent, !fullRawBuffer.isEmpty,
           let unaryText = String(data: fullRawBuffer, encoding: .utf8) {
            try processResponsesEventJSON(
                unaryText,
                secrets: secrets,
                outputJSONBuffer: &outputJSONBuffer,
                emittedReplyPreview: &emittedReplyPreview,
                usageInputTokens: &usageInputTokens,
                onPreviewDelta: onPreviewDelta
            )
        }

        return (outputJSONBuffer, usageInputTokens)
    }

    private func processResponsesEventJSON(
        _ eventString: String,
        secrets: [String],
        outputJSONBuffer: inout String,
        emittedReplyPreview: inout String,
        usageInputTokens: inout Int?,
        onPreviewDelta: @Sendable (String) -> Void
    ) throws {
        guard let data = eventString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let errorObj = root["error"] as? [String: Any] {
            throw Self.mapStreamErrorObject(errorObj, secrets: secrets)
        }

        let eventType = root["type"] as? String
        if eventType == "response.failed" || eventType == "error" {
            if let resp = root["response"] as? [String: Any],
               let errObj = resp["error"] as? [String: Any] {
                throw Self.mapStreamErrorObject(errObj, secrets: secrets)
            }
            throw ProviderError.networkError("Responses stream reported failure event.")
        }

        if eventType == "response.output_text.delta",
           let delta = root["delta"] as? String {
            outputJSONBuffer.append(delta)
            Self.emitIncrementalReplyPreview(
                from: outputJSONBuffer,
                emittedSoFar: &emittedReplyPreview,
                onPreviewDelta: onPreviewDelta
            )
            return
        }

        if eventType == "response.function_call_arguments.delta",
           let delta = root["delta"] as? String {
            outputJSONBuffer.append(delta)
            Self.emitIncrementalReplyPreview(
                from: outputJSONBuffer,
                emittedSoFar: &emittedReplyPreview,
                onPreviewDelta: onPreviewDelta
            )
            return
        }

        if eventType == "response.output_text.done",
           let fullText = root["text"] as? String,
           outputJSONBuffer.isEmpty {
            outputJSONBuffer = fullText
            Self.emitIncrementalReplyPreview(
                from: outputJSONBuffer,
                emittedSoFar: &emittedReplyPreview,
                onPreviewDelta: onPreviewDelta
            )
        }

        let responseDict = (root["response"] as? [String: Any]) ?? root
        if let usage = responseDict["usage"] as? [String: Any] {
            if let inputTok = usage["input_tokens"] as? Int {
                usageInputTokens = inputTok
            } else if let promptTok = usage["prompt_tokens"] as? Int {
                usageInputTokens = promptTok
            }
        }

        if outputJSONBuffer.isEmpty {
            if let topOutputText = responseDict["output_text"] as? String, !topOutputText.isEmpty {
                outputJSONBuffer = topOutputText
            } else if let outputItems = responseDict["output"] as? [[String: Any]] {
                for item in outputItems {
                    if let args = item["arguments"] as? String, !args.isEmpty {
                        outputJSONBuffer = args
                        break
                    }
                    if let contentItems = item["content"] as? [[String: Any]] {
                        for content in contentItems {
                            if let text = content["text"] as? String, !text.isEmpty {
                                outputJSONBuffer.append(text)
                            }
                        }
                    }
                }
            }
            if !outputJSONBuffer.isEmpty {
                Self.emitIncrementalReplyPreview(
                    from: outputJSONBuffer,
                    emittedSoFar: &emittedReplyPreview,
                    onPreviewDelta: onPreviewDelta
                )
            }
        }
    }

    private func consumeChatCompletionsStream(
        _ chunks: AsyncThrowingStream<Data, Error>,
        secrets: [String],
        abortToken: AbortToken,
        onPreviewDelta: @Sendable (String) -> Void
    ) async throws -> (jsonText: String, inputTokens: Int?) {
        var lineAccumulator = SSELineAccumulator()
        var fullRawBuffer = Data()
        var outputJSONBuffer = ""
        var emittedReplyPreview = ""
        var usageInputTokens: Int?
        var sawSSEDataEvent = false

        for try await chunk in chunks {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            fullRawBuffer.append(chunk)
            for dataPayload in lineAccumulator.append(chunk) {
                sawSSEDataEvent = true
                if dataPayload == "[DONE]" {
                    continue
                }
                try processChatCompletionChunkJSON(
                    dataPayload,
                    secrets: secrets,
                    outputJSONBuffer: &outputJSONBuffer,
                    emittedReplyPreview: &emittedReplyPreview,
                    usageInputTokens: &usageInputTokens,
                    onPreviewDelta: onPreviewDelta
                )
            }
        }

        for dataPayload in lineAccumulator.flushRemaining() {
            sawSSEDataEvent = true
            if dataPayload == "[DONE]" {
                continue
            }
            try processChatCompletionChunkJSON(
                dataPayload,
                secrets: secrets,
                outputJSONBuffer: &outputJSONBuffer,
                emittedReplyPreview: &emittedReplyPreview,
                usageInputTokens: &usageInputTokens,
                onPreviewDelta: onPreviewDelta
            )
        }

        if !sawSSEDataEvent, !fullRawBuffer.isEmpty,
           let unaryText = String(data: fullRawBuffer, encoding: .utf8) {
            try processChatCompletionChunkJSON(
                unaryText,
                secrets: secrets,
                outputJSONBuffer: &outputJSONBuffer,
                emittedReplyPreview: &emittedReplyPreview,
                usageInputTokens: &usageInputTokens,
                onPreviewDelta: onPreviewDelta
            )
        }

        return (outputJSONBuffer, usageInputTokens)
    }

    private func processChatCompletionChunkJSON(
        _ chunkString: String,
        secrets: [String],
        outputJSONBuffer: inout String,
        emittedReplyPreview: inout String,
        usageInputTokens: inout Int?,
        onPreviewDelta: @Sendable (String) -> Void
    ) throws {
        guard let data = chunkString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let errorObj = root["error"] as? [String: Any] {
            throw Self.mapStreamErrorObject(errorObj, secrets: secrets)
        }

        if let usage = root["usage"] as? [String: Any],
           let promptTokens = usage["prompt_tokens"] as? Int {
            usageInputTokens = promptTokens
        }

        guard let choices = root["choices"] as? [[String: Any]],
              let firstChoice = choices.first else {
            return
        }

        if let delta = firstChoice["delta"] as? [String: Any] {
            if let contentDelta = delta["content"] as? String, !contentDelta.isEmpty {
                outputJSONBuffer.append(contentDelta)
            }
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for call in toolCalls {
                    if let fn = call["function"] as? [String: Any],
                       let argDelta = fn["arguments"] as? String {
                        outputJSONBuffer.append(argDelta)
                    }
                }
            }
            Self.emitIncrementalReplyPreview(
                from: outputJSONBuffer,
                emittedSoFar: &emittedReplyPreview,
                onPreviewDelta: onPreviewDelta
            )
            return
        }

        if outputJSONBuffer.isEmpty, let message = firstChoice["message"] as? [String: Any] {
            if let toolCalls = message["tool_calls"] as? [[String: Any]],
               let firstTool = toolCalls.first,
               let fn = firstTool["function"] as? [String: Any],
               let args = fn["arguments"] as? String,
               !args.isEmpty {
                outputJSONBuffer = args
            } else if let content = message["content"] as? String, !content.isEmpty {
                outputJSONBuffer = content
            }
            Self.emitIncrementalReplyPreview(
                from: outputJSONBuffer,
                emittedSoFar: &emittedReplyPreview,
                onPreviewDelta: onPreviewDelta
            )
        }
    }

    // MARK: - Request Builders & Schema

    static func resolveEndpointURL(baseURLString: String, apiStyle: OpenAIAPIStyle) -> URL? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }

        var path = components.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/" {
            path = ""
        }

        let targetSuffix = (apiStyle == .responses) ? "/responses" : "/chat/completions"
        if path.hasSuffix(targetSuffix) {
            components.path = path
        } else if path.isEmpty {
            components.path = "/v1" + targetSuffix
        } else if path.hasSuffix("/v1") || path.contains("/v1beta") {
            components.path = path + targetSuffix
        } else {
            components.path = path + "/v1" + targetSuffix
        }

        return components.url
    }

    static func makeResponsesRequestBody(
        modelID: String,
        rendered: RenderedPrompt,
        payload: PromptPayload,
        acceptsStillImages: Bool,
        maxResponseTokens: Int,
        useStrictJSONSchema: Bool
    ) throws -> Data {
        var contentItems: [[String: Any]] = [
            [
                "type": "input_text",
                "text": rendered.dynamicObservationSection
            ]
        ]

        if acceptsStillImages, let pngData = payload.roiImagePNG, !pngData.isEmpty {
            let dataURI = "data:image/png;base64,\(pngData.base64EncodedString())"
            contentItems.append([
                "type": "input_image",
                "image_url": dataURI
            ])
        }

        let textFormat: [String: Any]
        if useStrictJSONSchema {
            textFormat = [
                "type": "json_schema",
                "name": "step_decision",
                "strict": true,
                "schema": stepDecisionJSONSchema()
            ]
        } else {
            textFormat = [
                "type": "json_object"
            ]
        }

        let body: [String: Any] = [
            "model": modelID,
            "store": false,
            "stream": true,
            "max_output_tokens": max(64, maxResponseTokens),
            "instructions": rendered.stablePrefix,
            "input": [
                [
                    "role": "user",
                    "content": contentItems
                ]
            ],
            "text": [
                "format": textFormat
            ]
        ]

        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func makeChatCompletionsRequestBody(
        modelID: String,
        rendered: RenderedPrompt,
        payload: PromptPayload,
        acceptsStillImages: Bool,
        maxResponseTokens: Int,
        structuredMode: StructuredOutputMode
    ) throws -> Data {
        let userContent: Any
        if acceptsStillImages, let pngData = payload.roiImagePNG, !pngData.isEmpty {
            let dataURI = "data:image/png;base64,\(pngData.base64EncodedString())"
            userContent = [
                [
                    "type": "text",
                    "text": rendered.dynamicObservationSection
                ],
                [
                    "type": "image_url",
                    "image_url": [
                        "url": dataURI
                    ]
                ]
            ]
        } else {
            userContent = rendered.dynamicObservationSection
        }

        var body: [String: Any] = [
            "model": modelID,
            "stream": true,
            "max_tokens": max(64, maxResponseTokens),
            "messages": [
                [
                    "role": "system",
                    "content": rendered.stablePrefix
                ],
                [
                    "role": "user",
                    "content": userContent
                ]
            ]
        ]

        switch structuredMode {
        case .jsonSchema, .generable:
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": [
                    "name": "step_decision",
                    "strict": true,
                    "schema": stepDecisionJSONSchema()
                ]
            ]
        case .toolCallJSON:
            body["tools"] = [
                [
                    "type": "function",
                    "function": [
                        "name": "emit_step_decision",
                        "description": "Emit the grounded single-step desktop StepDecision.",
                        "strict": true,
                        "parameters": stepDecisionJSONSchema()
                    ]
                ]
            ]
            body["tool_choice"] = [
                "type": "function",
                "function": [
                    "name": "emit_step_decision"
                ]
            ]
        case .promptValidatedJSON:
            break
        }

        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func stepDecisionJSONSchema() -> [String: Any] {
        StepDecisionJSONCodec.schemaObject()
    }

    // MARK: - Wire JSON Validation & Decoding

    static func decodeValidatedStepDecision(
        from rawText: String,
        knownCandidateIDs: Set<String>? = nil
    ) throws -> StepDecision {
        let stripped = stripOptionalMarkdownFence(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, let data = stripped.data(using: .utf8) else {
            throw ProviderError.invalidStructuredOutput("Empty structured response payload.")
        }

        do {
            let wire = try JSONDecoder().decode(WireStepDecision.self, from: data)
            return try wire.toCoreStepDecision(knownCandidateIDs: knownCandidateIDs)
        } catch let providerError as ProviderError {
            throw providerError
        } catch {
            throw ProviderError.invalidStructuredOutput(
                "Malformed StepDecision JSON: \(String(describing: error))"
            )
        }
    }

    static func normalizeWireCandidateID(
        _ rawID: String,
        knownCandidateIDs: Set<String>? = nil
    ) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }
        // Preserve exact candidate matching for already-prefixed IDs.
        if trimmed.hasPrefix("#") {
            return trimmed
        }
        let prefixed = "#\(trimmed)"
        if let knownCandidateIDs {
            if knownCandidateIDs.contains(trimmed) {
                return trimmed
            }
            if knownCandidateIDs.contains(prefixed) {
                return prefixed
            }
            // Unknown bare ID: never promote to a synthetic `#` ID.
            return trimmed
        }
        // Snapshot-less wire decode: normalize only canonical Skydive candidate tokens (`e<N>` / `o<M>`).
        if isCanonicalBareCandidateToken(trimmed) {
            return prefixed
        }
        return trimmed
    }

    private static func isCanonicalBareCandidateToken(_ token: String) -> Bool {
        guard let prefix = token.first, prefix == "e" || prefix == "o" else {
            return false
        }
        let digits = token.dropFirst()
        guard let firstDigit = digits.first, firstDigit >= "1" && firstDigit <= "9" else {
            return false
        }
        return digits.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    static func extractPartialReplyText(from partialJSON: String) -> String? {
        guard let keyRange = partialJSON.range(of: "\"replyText\"") else {
            return nil
        }
        var cursor = keyRange.upperBound
        while cursor < partialJSON.endIndex, partialJSON[cursor].isWhitespace {
            cursor = partialJSON.index(after: cursor)
        }
        guard cursor < partialJSON.endIndex, partialJSON[cursor] == ":" else {
            return nil
        }
        cursor = partialJSON.index(after: cursor)
        while cursor < partialJSON.endIndex, partialJSON[cursor].isWhitespace {
            cursor = partialJSON.index(after: cursor)
        }
        guard cursor < partialJSON.endIndex, partialJSON[cursor] == "\"" else {
            return nil
        }
        cursor = partialJSON.index(after: cursor)

        var decoded = ""
        while cursor < partialJSON.endIndex {
            let ch = partialJSON[cursor]
            if ch == "\"" {
                return decoded
            }
            if ch == "\\" {
                let nextIdx = partialJSON.index(after: cursor)
                guard nextIdx < partialJSON.endIndex else {
                    // Incomplete escape sequence at chunk boundary; emit up to here.
                    return decoded
                }
                let esc = partialJSON[nextIdx]
                switch esc {
                case "\"":
                    decoded.append("\"")
                    cursor = partialJSON.index(after: nextIdx)
                case "\\":
                    decoded.append("\\")
                    cursor = partialJSON.index(after: nextIdx)
                case "/":
                    decoded.append("/")
                    cursor = partialJSON.index(after: nextIdx)
                case "n":
                    decoded.append("\n")
                    cursor = partialJSON.index(after: nextIdx)
                case "r":
                    decoded.append("\r")
                    cursor = partialJSON.index(after: nextIdx)
                case "t":
                    decoded.append("\t")
                    cursor = partialJSON.index(after: nextIdx)
                case "u":
                    let hexStart = partialJSON.index(after: nextIdx)
                    guard let hexEnd = partialJSON.index(hexStart, offsetBy: 4, limitedBy: partialJSON.endIndex) else {
                        return decoded
                    }
                    let hex = String(partialJSON[hexStart..<hexEnd])
                    if let codePoint = UInt32(hex, radix: 16),
                       let scalar = UnicodeScalar(codePoint) {
                        decoded.unicodeScalars.append(scalar)
                    }
                    cursor = hexEnd
                default:
                    decoded.append(esc)
                    cursor = partialJSON.index(after: nextIdx)
                }
            } else {
                decoded.append(ch)
                cursor = partialJSON.index(after: cursor)
            }
        }

        return decoded
    }

    // MARK: - Private Utilities

    private func effectiveStructuredOutputMode() -> StructuredOutputMode {
        if configuration.structuredJSONOverride == false {
            return .promptValidatedJSON
        }
        if configuration.apiStyle == .chatCompletions && prefersToolCallFallbackOnChatCompletions {
            return .toolCallJSON
        }
        return .jsonSchema
    }

    private func resolveAPIKey() async throws -> String? {
        let raw = try await apiKeyProvider()
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func computeTransmitsExternally(
        configuration: EndpointConfiguration,
        ollamaLocalityStatus: OllamaLocalityStatus?
    ) -> Bool {
        guard let origin = configuration.canonicalOrigin else {
            return true
        }
        let isLoopbackHost = origin.host == "127.0.0.1"
            || origin.host == "localhost"
            || origin.host == "::1"
            || origin.host == "[::1]"

        guard isLoopbackHost else {
            return true
        }

        if configuration.preset == .ollama {
            // Fail-closed: Ollama on localhost only counts as 0-bytes-external when weights are verified local.
            guard let ollamaLocalityStatus, ollamaLocalityStatus.isVerifiedLocal else {
                return true
            }
            return false
        }

        return false
    }

    private static func emitIncrementalReplyPreview(
        from jsonBuffer: String,
        emittedSoFar: inout String,
        onPreviewDelta: @Sendable (String) -> Void
    ) {
        guard let extracted = extractPartialReplyText(from: jsonBuffer),
              !extracted.isEmpty else {
            return
        }
        if extracted.count > emittedSoFar.count, extracted.hasPrefix(emittedSoFar) {
            let suffix = String(extracted.dropFirst(emittedSoFar.count))
            emittedSoFar = extracted
            if !suffix.isEmpty {
                onPreviewDelta(suffix)
            }
        } else if emittedSoFar.isEmpty {
            emittedSoFar = extracted
            onPreviewDelta(extracted)
        }
    }

    private static func mapStreamErrorObject(
        _ errorObj: [String: Any],
        secrets: [String]
    ) -> ProviderError {
        let code = (errorObj["code"] as? String)?.lowercased() ?? ""
        let type = (errorObj["type"] as? String)?.lowercased() ?? ""
        let rawMessage = (errorObj["message"] as? String) ?? "Upstream stream error."
        let sanitizedMessage = OriginPinnedHTTPClient.redactCredentials(in: rawMessage, secrets: secrets)

        if code.contains("rate_limit")
            || code.contains("insufficient_quota")
            || type.contains("rate_limit")
            || type.contains("quota") {
            return .quotaOrRateLimited(retryAfterSeconds: nil)
        }
        if code.contains("invalid_api_key")
            || code.contains("auth")
            || type.contains("authentication")
            || type.contains("permission") {
            return .authRequired
        }
        return .networkError(sanitizedMessage)
    }

    private static func stripOptionalMarkdownFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else {
            return trimmed
        }
        var lines = trimmed.components(separatedBy: .newlines)
        if !lines.isEmpty, lines.first?.hasPrefix("```") == true {
            lines.removeFirst()
        }
        if !lines.isEmpty, lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func collectStreamString(_ chunks: AsyncThrowingStream<Data, Error>) async -> String {
        var collected = Data()
        do {
            for try await chunk in chunks {
                let remaining = max(0, 2_048 - collected.count)
                if remaining > 0 {
                    collected.append(chunk.prefix(remaining))
                }
                if collected.count >= 2_048 {
                    break
                }
            }
        } catch {
            // Best-effort snippet read.
        }
        return String(data: collected, encoding: .utf8)?
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ") ?? ""
    }
}

// MARK: - Incremental SSE Line Accumulator

private struct SSELineAccumulator: Sendable {
    private var pendingBytes = Data()
    private var activeEventDataLines: [String] = []

    mutating func append(_ chunk: Data) -> [String] {
        pendingBytes.append(chunk)
        var payloads: [String] = []

        while let newlineIndex = pendingBytes.firstIndex(of: 0x0A) {
            var lineData = Data(pendingBytes[..<newlineIndex])
            pendingBytes.removeSubrange(...newlineIndex)
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            let line = String(data: lineData, encoding: .utf8) ?? ""
            processLine(line, payloads: &payloads)
        }

        return payloads
    }

    mutating func flushRemaining() -> [String] {
        var payloads: [String] = []
        if !pendingBytes.isEmpty {
            var lineData = pendingBytes
            pendingBytes.removeAll()
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            let line = String(data: lineData, encoding: .utf8) ?? ""
            processLine(line, payloads: &payloads)
        }
        if !activeEventDataLines.isEmpty {
            payloads.append(activeEventDataLines.joined(separator: "\n"))
            activeEventDataLines.removeAll()
        }
        return payloads
    }

    private mutating func processLine(_ line: String, payloads: inout [String]) {
        if line.isEmpty {
            if !activeEventDataLines.isEmpty {
                payloads.append(activeEventDataLines.joined(separator: "\n"))
                activeEventDataLines.removeAll()
            }
            return
        }
        if line.hasPrefix(":") {
            return
        }
        if line.hasPrefix("data:") {
            var value = String(line.dropFirst(5))
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
            activeEventDataLines.append(value)
        }
    }
}

// MARK: - Wire JSON Decoders (Supports both JSON-Schema Objects & CoreGraphics CGRect Tuples)

private struct WireNormalizedRect: Decodable {
    let rect: CGRect

    private enum CodingKeys: String, CodingKey {
        case x
        case y
        case width
        case height
    }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            let x = try container.decode(Double.self, forKey: .x)
            let y = try container.decode(Double.self, forKey: .y)
            let w = try container.decode(Double.self, forKey: .width)
            let h = try container.decode(Double.self, forKey: .height)
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite else {
                throw ProviderError.invalidStructuredOutput("normalizedRect contains non-finite numbers.")
            }
            self.rect = CGRect(x: x, y: y, width: w, height: h)
            return
        }
        self.rect = try CGRect(from: decoder)
    }
}

private struct WireAnnotationSpec: Decodable {
    let id: String
    let shape: AnnotationSpec.Shape
    let targetCandidateID: String?
    let normalizedRect: WireNormalizedRect?
    let colorHex: String?
    let backgroundHex: String?
    let text: String?

    func toCore(knownCandidateIDs: Set<String>? = nil) throws -> AnnotationSpec {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw ProviderError.invalidStructuredOutput("Annotation id must not be empty.")
        }
        let normalizedTargetID: String?
        if let rawTargetID = targetCandidateID {
            let trimmedTargetID = rawTargetID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTargetID.isEmpty {
                normalizedTargetID = nil
            } else if trimmedTargetID == "#" {
                throw ProviderError.invalidStructuredOutput("Annotation targetCandidateID must not be empty.")
            } else {
                normalizedTargetID = OpenAICompatibleBackend.normalizeWireCandidateID(
                    trimmedTargetID,
                    knownCandidateIDs: knownCandidateIDs
                )
            }
        } else {
            normalizedTargetID = nil
        }
        return AnnotationSpec(
            id: trimmedID,
            shape: shape,
            targetCandidateID: normalizedTargetID,
            normalizedRect: normalizedRect?.rect,
            colorHex: colorHex,
            backgroundHex: backgroundHex,
            text: text
        )
    }
}

private struct WireActionTarget: Decodable {
    let target: ActionTarget

    private enum CodingKeys: String, CodingKey {
        case type
        case candidateID
        case cropID
        case nx
        case ny
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let rawID = try? single.decode(String.self) {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "#" else {
                throw ProviderError.invalidStructuredOutput("ActionTarget candidateID must not be empty.")
            }
            self.target = .candidateID(trimmed)
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let explicitType = try container.decodeIfPresent(String.self, forKey: .type)

        if explicitType == "candidateID" || (explicitType == nil && container.contains(.candidateID)) {
            if let id = try container.decodeIfPresent(String.self, forKey: .candidateID) {
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed != "#" else {
                    throw ProviderError.invalidStructuredOutput("ActionTarget candidateID must not be empty.")
                }
                self.target = .candidateID(trimmed)
                return
            }
            if explicitType == "candidateID" {
                throw ProviderError.invalidStructuredOutput(
                    "ActionTarget with type='candidateID' missing candidateID string."
                )
            }
        }

        if explicitType == "roiPoint" || explicitType == nil {
            if let nx = try container.decodeIfPresent(Double.self, forKey: .nx),
               let ny = try container.decodeIfPresent(Double.self, forKey: .ny) {
                guard nx.isFinite, ny.isFinite, (0.0...1.0).contains(nx), (0.0...1.0).contains(ny) else {
                    throw ProviderError.invalidStructuredOutput(
                        "ActionTarget roiPoint coordinates must lie within 0.0...1.0."
                    )
                }
                let rawCrop = try container.decodeIfPresent(String.self, forKey: .cropID)
                let cropID = rawCrop?.trimmingCharacters(in: .whitespacesAndNewlines)
                self.target = .roiPoint(
                    cropID: (cropID?.isEmpty == false) ? cropID! : "roi_current",
                    nx: nx,
                    ny: ny
                )
                return
            }
        }

        throw ProviderError.invalidStructuredOutput("ActionTarget missing valid candidateID or roiPoint fields.")
    }

    func toCore(knownCandidateIDs: Set<String>? = nil) -> ActionTarget {
        switch target {
        case .candidateID(let rawID):
            return .candidateID(
                OpenAICompatibleBackend.normalizeWireCandidateID(
                    rawID,
                    knownCandidateIDs: knownCandidateIDs
                )
            )
        case .roiPoint:
            return target
        }
    }
}

private struct WireActionSpec: Decodable {
    let target: WireActionTarget?
    let kind: ActionKind
    let parameters: ActionParameters?
    let modelConsequenceHint: ConsequenceClass?
    let expectedDelta: String?

    func toCore(knownCandidateIDs: Set<String>? = nil) throws -> ActionSpec {
        let mappedTarget = target?.toCore(knownCandidateIDs: knownCandidateIDs)
        var normalizedParameters = parameters ?? .empty
        if let rawDragID = normalizedParameters.dragToCandidateID {
            let trimmedDragID = rawDragID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedDragID.isEmpty {
                normalizedParameters.dragToCandidateID = nil
            } else if trimmedDragID == "#" {
                throw ProviderError.invalidStructuredOutput("ActionParameters dragToCandidateID must not be empty.")
            } else {
                normalizedParameters.dragToCandidateID = OpenAICompatibleBackend.normalizeWireCandidateID(
                    trimmedDragID,
                    knownCandidateIDs: knownCandidateIDs
                )
            }
        }

        switch kind {
        case .click, .doubleClick, .rightClick, .drag:
            guard mappedTarget != nil else {
                throw ProviderError.invalidStructuredOutput(
                    "Action '\(kind.rawValue)' requires a non-null target."
                )
            }
        case .setValue:
            guard mappedTarget != nil, normalizedParameters.text != nil else {
                throw ProviderError.invalidStructuredOutput(
                    "Action 'setValue' requires a non-null target and non-null parameters.text."
                )
            }
        case .typeText:
            guard normalizedParameters.text != nil else {
                throw ProviderError.invalidStructuredOutput(
                    "Action 'typeText' requires non-null parameters.text."
                )
            }
        case .shortcut:
            let trimmedCombo = normalizedParameters.keyCombo?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedCombo.isEmpty else {
                throw ProviderError.invalidStructuredOutput(
                    "Action 'shortcut' requires a non-empty parameters.keyCombo."
                )
            }
        case .scroll:
            guard normalizedParameters.scrollDeltaXPt != nil || normalizedParameters.scrollDeltaYPt != nil else {
                throw ProviderError.invalidStructuredOutput(
                    "Action 'scroll' requires parameters.scrollDeltaXPt or parameters.scrollDeltaYPt."
                )
            }
        case .activateApp:
            break
        }

        return ActionSpec(
            target: mappedTarget,
            kind: kind,
            parameters: normalizedParameters,
            modelConsequenceHint: modelConsequenceHint ?? .none,
            expectedDelta: expectedDelta
        )
    }
}

private struct WireStepDecision: Decodable {
    let mode: StepDecision.Mode
    let replyText: String
    let annotations: [WireAnnotationSpec]?
    let action: WireActionSpec?

    func toCoreStepDecision(knownCandidateIDs: Set<String>? = nil) throws -> StepDecision {
        let mappedAnnotations = try annotations?.map {
            try $0.toCore(knownCandidateIDs: knownCandidateIDs)
        }
        let mappedAction = try action?.toCore(knownCandidateIDs: knownCandidateIDs)
        if mode == .act && mappedAction == nil {
            throw ProviderError.invalidStructuredOutput("StepDecision mode 'act' requires a non-null action.")
        }
        return StepDecision(
            mode: mode,
            replyText: replyText,
            annotations: mappedAnnotations,
            action: mappedAction
        )
    }
}
