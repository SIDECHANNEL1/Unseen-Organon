import Foundation
import SkydiveCore

public actor AnthropicAPIBackend: ModelBackend {
    public static let defaultOrigin = CanonicalOrigin(scheme: "https", host: "api.anthropic.com", port: 443)
    public static let defaultBaseURLString = "https://api.anthropic.com"
    public static let anthropicVersion = "2023-06-01"
    public static let decisionToolName = "emit_step_decision"

    public nonisolated let id: BackendID
    public nonisolated let latencyClass: BackendLatencyClass = .classADirectAPI
    public nonisolated let speedTier: ModelSpeedTier

    private let configuration: EndpointConfiguration
    private let transport: any HTTPTransport
    private let apiKeyProvider: @Sendable () async throws -> String?
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private var activeTurn: (token: UInt64, task: Task<Void, Never>)?
    private var latestTurnToken: UInt64 = 0
    private var onWaitingForPriorTurnForTesting: (@Sendable (UInt64) -> Void)?
    func setOnWaitingForPriorTurnForTesting(_ handler: (@Sendable (UInt64) -> Void)?) { onWaitingForPriorTurnForTesting = handler }

    public init(
        configuration: EndpointConfiguration,
        backendID: BackendID? = nil,
        speedTier: ModelSpeedTier = .standard,
        transport: (any HTTPTransport)? = nil,
        apiKeyProvider: @escaping @Sendable () async throws -> String? = { nil },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = backendID ?? .anthropicAPI(endpointID: configuration.id)
        self.speedTier = speedTier
        self.configuration = configuration
        self.transport = transport ?? URLSessionHTTPTransport(pinnedOrigin: Self.resolveOrigin(from: configuration))
        self.apiKeyProvider = apiKeyProvider
        self.sleep = sleep
        self.now = now
    }

    public init(
        configuration: EndpointConfiguration,
        secretStore: KeychainSecretStore,
        backendID: BackendID? = nil,
        speedTier: ModelSpeedTier = .standard,
        transport: (any HTTPTransport)? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let pinnedOrigin = Self.resolveOrigin(from: configuration)
        self.init(
            configuration: configuration,
            backendID: backendID,
            speedTier: speedTier,
            transport: transport,
            apiKeyProvider: {
                guard let pinnedOrigin else { return nil }
                return try await secretStore.loadAPIKey(for: pinnedOrigin)
            },
            sleep: sleep,
            now: now
        )
    }

    public static func resolveOrigin(from configuration: EndpointConfiguration) -> CanonicalOrigin? {
        let trimmed = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultOrigin }
        guard let origin = configuration.canonicalOrigin, origin.scheme == "https" else { return nil }
        return origin
    }

    public static func resolveMessagesURL(from configuration: EndpointConfiguration) -> URL? {
        let trimmed = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return URL(string: "\(defaultBaseURLString)/v1/messages") }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              CanonicalOrigin(urlString: trimmed)?.scheme == "https" else { return nil }

        var normalized = components
        var path = normalized.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/v1/messages") { normalized.path = path }
        else if path.hasSuffix("/v1") { normalized.path = "\(path)/messages" }
        else if path.isEmpty || path == "/" { normalized.path = "/v1/messages" }
        else { normalized.path = "\(path)/v1/messages" }
        return normalized.url
    }

    public func probeReadiness() async -> BackendReadiness {
        guard Self.resolveOrigin(from: configuration) != nil,
              Self.resolveMessagesURL(from: configuration) != nil else {
            return .networkError("Invalid Anthropic endpoint URL.")
        }
        guard !configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .unavailable(.runtimeMissingOrInvalid)
        }
        guard let key = try? await resolveNormalizedAPIKey(), !key.isEmpty else { return .authRequired }
        return .ready
    }

    public func capabilities() async -> CapabilityDescriptor {
        let useToolSchema = (configuration.structuredJSONOverride != false)
        return CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: configuration.effectiveAcceptsStillImages,
            acceptsLiveAudio: false,
            acceptsLiveVideo: false,
            supportsModelSpeedTiers: ModelSpeedTier.allCases.map(\.displayName),
            structuredOutput: useToolSchema ? .toolCallJSON : .promptValidatedJSON,
            supportsStreaming: true,
            contextWindowTokens: 200_000,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: false
        )
    }

    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var modalities: Set<TransmittedModality> = [.systemPrompt, .userTranscript, .axOcrCandidates]
        if activeCustomRuleCount > 0 { modalities.insert(.customInstructions) }
        if imageAttached && configuration.effectiveAcceptsStillImages { modalities.insert(.stillImageROI) }
        let origin = Self.resolveOrigin(from: configuration) ?? Self.defaultOrigin
        let trimmedModel = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelDisplay = trimmedModel.isEmpty ? "claude" : trimmedModel
        return ProvenanceBadge(
            brainLabel: "Anthropic API (\(modelDisplay)) -> \(origin.host)", payerLabel: "User API Key",
            transmittedModalities: modalities, transmitsExternally: true,
            activeCustomRuleCount: activeCustomRuleCount,
            motorEnvironmentLabel: ProvenanceBadge.defaultMotorEnvironmentLabel, sourceEndpointID: configuration.id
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
                await self.executeTurn(request: request, abortToken: abortToken, continuation: continuation)
            }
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
                guard let pinnedOrigin = Self.resolveOrigin(from: self.configuration),
                      let messagesURL = Self.resolveMessagesURL(from: self.configuration) else {
                    throw ProviderError.networkError("Invalid Anthropic endpoint URL.")
                }
                let modelID = self.configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !modelID.isEmpty else { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }
                guard let apiKey = try await self.resolveNormalizedAPIKey(), !apiKey.isEmpty else {
                    throw ProviderError.authRequired
                }

                let rendered = PromptRenderer.render(
                    payload: request.payload, includeSchemaGuidance: true, activeLanguageCode: request.activeLanguageCode
                )
                let useToolSchema = (self.configuration.structuredJSONOverride != false)
                let body = try Self.makeMessagesRequestBody(
                    modelID: modelID, rendered: rendered, request: request,
                    acceptsStillImages: self.configuration.effectiveAcceptsStillImages, speedTier: self.speedTier,
                    useToolSchema: useToolSchema
                )

                var urlRequest = URLRequest(url: messagesURL)
                urlRequest.httpMethod = "POST"
                urlRequest.httpBody = body
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                urlRequest.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")

                let httpClient = OriginPinnedHTTPClient(
                    pinnedOrigin: pinnedOrigin, transport: self.transport,
                    sleep: self.sleep, now: self.now, redactedSecrets: [apiKey]
                )
                let streamResponse = try await httpClient.stream(
                    urlRequest, bearerToken: nil, additionalRedactedSecrets: [apiKey],
                    passThroughClientErrors: [529], abortToken: abortToken
                )
                if streamResponse.statusCode == 529 {
                    let retryAfter = Self.parseRetryAfterSeconds(streamResponse.headerValue(for: "Retry-After"), now: self.now())
                    throw ProviderError.quotaOrRateLimited(retryAfterSeconds: retryAfter)
                }

                let parsed = try await Self.consumeSSEStream(
                    chunks: streamResponse.chunks, apiKey: apiKey, useToolSchema: useToolSchema, abortToken: abortToken,
                    onPreviewDelta: { delta in continuation.yield(.replyPreviewDelta(delta)) }
                )
                try abortToken.throwIfAborted()
                try Task.checkCancellation()

                let knownIDs = Set(request.payload.candidates.map(\.id))
                let decision = try Self.decodeDecision(from: parsed, useToolSchema: useToolSchema, knownCandidateIDs: knownIDs)
                let fallbackTokens = await self.countTokens(for: request.payload)
                let promptTokens = parsed.reportedInputTokens > 0 ? parsed.reportedInputTokens : fallbackTokens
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
    }

    private func resolveNormalizedAPIKey() async throws -> String? {
        guard let trimmed = try await apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: - Request Builder

    static func makeMessagesRequestBody(
        modelID: String,
        rendered: RenderedPrompt,
        request: DecisionRequest,
        acceptsStillImages: Bool,
        speedTier: ModelSpeedTier,
        useToolSchema: Bool = true
    ) throws -> Data {
        var userBlocks: [[String: Any]] = [["type": "text", "text": rendered.dynamicObservationSection]]
        if acceptsStillImages, let png = request.payload.roiImagePNG, !png.isEmpty {
            userBlocks.append([
                "type": "image",
                "source": ["type": "base64", "media_type": "image/png", "data": png.base64EncodedString()]
            ])
        }
        let maxTokens = (speedTier == .fastest) ? min(max(64, request.maxResponseTokens), 1_024) : max(64, request.maxResponseTokens)
        var payload: [String: Any] = [
            "model": modelID,
            "max_tokens": maxTokens,
            "stream": true,
            "system": [["type": "text", "text": rendered.stablePrefix, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": userBlocks]]
        ]
        if useToolSchema {
            payload["tools"] = [[
                "name": Self.decisionToolName,
                "description": "Emit a single grounded Skydive StepDecision JSON object.",
                "input_schema": StepDecisionJSONCodec.schemaObject()
            ]]
            payload["tool_choice"] = ["type": "tool", "name": Self.decisionToolName, "disable_parallel_tool_use": true]
        }
        if speedTier == .fastest { payload["temperature"] = 0.0 }
        do { return try JSONSerialization.data(withJSONObject: payload, options: []) }
        catch { throw ProviderError.networkError("Failed to encode Anthropic Messages request body.") }
    }

    // MARK: - SSE Parsing

    private struct ParsedSSEAccumulator: Sendable {
        var sawMessageStart = false
        var sawMessageDelta = false
        var sawMessageStop = false
        var openBlockIndex: Int?
        var openBlockIsDecisionTool = false
        var openBlockIsText = false
        var decisionToolBlockIndex: Int?
        var decisionToolBlockClosed = false
        var textBlockClosed = false
        var toolUseBlockCount = 0
        var stopReason: String?
        var toolJSONBuffer = ""
        var textJSONBuffer = ""
        var toolObjectJSONData: Data?
        var emittedPreview = ""
        var reportedInputTokens = 0
    }

    private static func consumeSSEStream(
        chunks: AsyncThrowingStream<Data, Error>,
        apiKey: String,
        useToolSchema: Bool,
        abortToken: AbortToken,
        onPreviewDelta: @Sendable (String) -> Void
    ) async throws -> ParsedSSEAccumulator {
        var accumulator = ParsedSSEAccumulator()
        var pendingData = Data()
        var currentEventName: String?
        var currentDataLines: [String] = []

        func processLine(_ rawLine: String) throws {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.isEmpty {
                try dispatchFrame(eventName: currentEventName, dataLines: currentDataLines, accumulator: &accumulator, apiKey: apiKey, useToolSchema: useToolSchema, onPreviewDelta: onPreviewDelta)
                currentEventName = nil
                currentDataLines.removeAll(keepingCapacity: true)
                return
            }
            if line.hasPrefix(":") { return }
            if line.hasPrefix("event:") {
                let value = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                currentEventName = value.isEmpty ? nil : value
            } else if line.hasPrefix("data:") {
                let value = String(line.dropFirst(5))
                currentDataLines.append(value.hasPrefix(" ") ? String(value.dropFirst()) : value)
            }
        }

        for try await chunk in chunks {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()
            pendingData.append(chunk)
            while let newlineIndex = pendingData.firstIndex(of: 0x0A) {
                let lineData = Data(pendingData[..<newlineIndex])
                pendingData.removeSubrange(...newlineIndex)
                if let line = String(data: lineData, encoding: .utf8) { try processLine(line) }
                else { throw ProviderError.invalidStructuredOutput("Invalid UTF-8 in Anthropic SSE stream.") }
            }
        }
        if !pendingData.isEmpty {
            guard let trailing = String(data: pendingData, encoding: .utf8) else {
                throw ProviderError.invalidStructuredOutput("Invalid trailing UTF-8 in Anthropic SSE stream.")
            }
            try processLine(trailing)
        }
        try dispatchFrame(eventName: currentEventName, dataLines: currentDataLines, accumulator: &accumulator, apiKey: apiKey, useToolSchema: useToolSchema, onPreviewDelta: onPreviewDelta)

        guard accumulator.sawMessageStart else { throw ProviderError.invalidStructuredOutput("Anthropic stream missing message_start.") }
        guard accumulator.openBlockIndex == nil else { throw ProviderError.invalidStructuredOutput("Anthropic content block was not closed cleanly.") }
        if useToolSchema {
            guard accumulator.toolUseBlockCount == 1, accumulator.decisionToolBlockClosed else { throw ProviderError.invalidStructuredOutput("Anthropic stream must contain one closed tool_use block.") }
            guard accumulator.stopReason == "tool_use" else { throw ProviderError.invalidStructuredOutput("Anthropic stream did not end with stop_reason 'tool_use'.") }
        } else {
            guard accumulator.textBlockClosed, !accumulator.textJSONBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.invalidStructuredOutput("Anthropic text stream missing closed JSON output.") }
            guard accumulator.stopReason == "end_turn" else { throw ProviderError.invalidStructuredOutput("Anthropic text stream did not end with stop_reason 'end_turn'.") }
        }
        guard accumulator.sawMessageStop else { throw ProviderError.invalidStructuredOutput("Anthropic stream missing message_stop.") }
        return accumulator
    }

    private static func dispatchFrame(
        eventName: String?,
        dataLines: [String],
        accumulator: inout ParsedSSEAccumulator,
        apiKey: String,
        useToolSchema: Bool,
        onPreviewDelta: @Sendable (String) -> Void
    ) throws {
        guard !dataLines.isEmpty else { return }
        let rawData = dataLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawData.isEmpty, rawData != "[DONE]" else { return }
        guard let jsonData = rawData.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw ProviderError.invalidStructuredOutput("Malformed Anthropic SSE JSON frame.")
        }

        let eventType = (object["type"] as? String) ?? eventName ?? ""
        switch eventType {
        case "ping":
            return
        case "message_start":
            guard !accumulator.sawMessageStart, !accumulator.sawMessageDelta, !accumulator.sawMessageStop else {
                throw ProviderError.invalidStructuredOutput("Unexpected duplicate or late Anthropic message_start.")
            }
            accumulator.sawMessageStart = true
            if let usage = (object["message"] as? [String: Any])?["usage"] as? [String: Any] {
                let total = try parseValidatedInputTokenTotal(from: usage)
                if total > 0 { accumulator.reportedInputTokens = total }
            }
        case "content_block_start":
            guard accumulator.sawMessageStart, !accumulator.sawMessageDelta, !accumulator.sawMessageStop,
                  accumulator.openBlockIndex == nil,
                  let index = object["index"] as? Int,
                  let block = object["content_block"] as? [String: Any],
                  let blockType = block["type"] as? String else {
                throw ProviderError.invalidStructuredOutput("Malformed Anthropic content_block_start state.")
            }
            if blockType == "tool_use" {
                guard useToolSchema, accumulator.toolUseBlockCount == 0 else {
                    throw ProviderError.invalidStructuredOutput("Unexpected or multiple Anthropic tool_use blocks.")
                }
                guard (block["name"] as? String) == Self.decisionToolName else {
                    throw ProviderError.invalidStructuredOutput("Unexpected Anthropic tool_use name.")
                }
                accumulator.toolUseBlockCount = 1
                accumulator.openBlockIndex = index
                accumulator.openBlockIsDecisionTool = true
                accumulator.openBlockIsText = false
                accumulator.decisionToolBlockIndex = index
                if let input = block["input"] as? [String: Any], !input.isEmpty,
                   let encoded = try? JSONSerialization.data(withJSONObject: input, options: []) {
                    accumulator.toolObjectJSONData = encoded
                }
            } else if blockType == "text" || blockType == "thinking" {
                accumulator.openBlockIndex = index
                accumulator.openBlockIsDecisionTool = false
                accumulator.openBlockIsText = (blockType == "text")
                if !useToolSchema, blockType == "text", let text = block["text"] as? String, !text.isEmpty {
                    accumulator.textJSONBuffer.append(text)
                }
            } else {
                throw ProviderError.invalidStructuredOutput("Unexpected Anthropic content_block type '\(blockType)'.")
            }
        case "content_block_delta":
            guard accumulator.sawMessageStart, !accumulator.sawMessageDelta, !accumulator.sawMessageStop,
                  let index = object["index"] as? Int,
                  accumulator.openBlockIndex == index,
                  let delta = object["delta"] as? [String: Any],
                  let deltaType = delta["type"] as? String else {
                throw ProviderError.invalidStructuredOutput("Malformed Anthropic content_block_delta state.")
            }
            if deltaType == "input_json_delta" {
                guard useToolSchema, accumulator.openBlockIsDecisionTool,
                      accumulator.decisionToolBlockIndex == index,
                      let partial = delta["partial_json"] as? String else {
                    throw ProviderError.invalidStructuredOutput("Unexpected Anthropic input_json_delta without matching open tool_use block.")
                }
                if !partial.isEmpty {
                    accumulator.toolJSONBuffer.append(partial)
                    StepDecisionJSONCodec.emitIncrementalReplyPreview(from: accumulator.toolJSONBuffer, emittedSoFar: &accumulator.emittedPreview, onPreviewDelta: onPreviewDelta)
                }
            } else if deltaType == "text_delta" || deltaType == "thinking_delta" || deltaType == "signature_delta" {
                guard !accumulator.openBlockIsDecisionTool else {
                    throw ProviderError.invalidStructuredOutput("Unexpected '\(deltaType)' inside Anthropic tool_use block.")
                }
                if !useToolSchema, deltaType == "text_delta", accumulator.openBlockIsText, let text = delta["text"] as? String, !text.isEmpty {
                    accumulator.textJSONBuffer.append(text)
                    StepDecisionJSONCodec.emitIncrementalReplyPreview(from: accumulator.textJSONBuffer, emittedSoFar: &accumulator.emittedPreview, onPreviewDelta: onPreviewDelta)
                }
            } else {
                throw ProviderError.invalidStructuredOutput("Unexpected Anthropic content_block_delta type '\(deltaType)'.")
            }
        case "content_block_stop":
            guard accumulator.sawMessageStart, !accumulator.sawMessageDelta, !accumulator.sawMessageStop,
                  let index = object["index"] as? Int,
                  accumulator.openBlockIndex == index else {
                throw ProviderError.invalidStructuredOutput("Mismatched Anthropic content_block_stop index.")
            }
            if accumulator.openBlockIsDecisionTool {
                accumulator.decisionToolBlockClosed = true
            } else if accumulator.openBlockIsText {
                accumulator.textBlockClosed = true
            }
            accumulator.openBlockIndex = nil
            accumulator.openBlockIsDecisionTool = false
            accumulator.openBlockIsText = false
        case "message_delta":
            let requiredBlockClosed = useToolSchema
                ? (accumulator.decisionToolBlockIndex != nil && accumulator.decisionToolBlockClosed)
                : accumulator.textBlockClosed
            guard accumulator.sawMessageStart, !accumulator.sawMessageDelta, !accumulator.sawMessageStop,
                  accumulator.openBlockIndex == nil, requiredBlockClosed, accumulator.stopReason == nil else {
                throw ProviderError.invalidStructuredOutput("Unexpected Anthropic message_delta state.")
            }
            accumulator.sawMessageDelta = true
            if let usage = object["usage"] as? [String: Any] {
                let total = try parseValidatedInputTokenTotal(from: usage)
                if total > accumulator.reportedInputTokens { accumulator.reportedInputTokens = total }
            }
            if let stopReason = (object["delta"] as? [String: Any])?["stop_reason"] as? String {
                accumulator.stopReason = stopReason
            }
        case "message_stop":
            guard accumulator.sawMessageStart, accumulator.sawMessageDelta, !accumulator.sawMessageStop,
                  accumulator.openBlockIndex == nil else {
                throw ProviderError.invalidStructuredOutput("Unexpected Anthropic message_stop state.")
            }
            accumulator.sawMessageStop = true
        case "error":
            throw mapSSEError(object, apiKey: apiKey)
        default:
            throw ProviderError.invalidStructuredOutput("Unexpected Anthropic SSE event type '\(eventType)'.")
        }
    }

    private static func parseValidatedUsageCount(_ usage: [String: Any], key: String) throws -> Int {
        guard let raw = usage[key], !(raw is NSNull) else { return 0 }
        guard CFGetTypeID(raw as AnyObject) != CFBooleanGetTypeID(),
              let value = raw as? Int, value >= 0 else {
            throw ProviderError.invalidStructuredOutput("Invalid negative or non-integer Anthropic usage '\(key)'.")
        }
        return value
    }

    private static func parseValidatedInputTokenTotal(from usage: [String: Any]) throws -> Int {
        var total = 0
        for key in ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"] {
            let count = try parseValidatedUsageCount(usage, key: key)
            let (sum, overflow) = total.addingReportingOverflow(count)
            guard !overflow else {
                throw ProviderError.invalidStructuredOutput("Anthropic usage token count overflow.")
            }
            total = sum
        }
        _ = try parseValidatedUsageCount(usage, key: "output_tokens")
        return total
    }

    private static func mapSSEError(_ object: [String: Any], apiKey: String) -> ProviderError {
        let errorObject = (object["error"] as? [String: Any]) ?? object
        let errorType = (errorObject["type"] as? String)?.lowercased() ?? ""
        let message = (errorObject["message"] as? String) ?? "Anthropic stream error."
        if errorType == "rate_limit_error" || errorType == "overloaded_error" {
            return .quotaOrRateLimited(retryAfterSeconds: nil)
        }
        if errorType == "authentication_error" || errorType == "permission_error" { return .authRequired }
        return .networkError(OriginPinnedHTTPClient.redactCredentials(in: message, secrets: [apiKey]))
    }

    private static func decodeDecision(from accumulator: ParsedSSEAccumulator, useToolSchema: Bool, knownCandidateIDs: Set<String>) throws -> StepDecision {
        if !useToolSchema {
            return try StepDecisionJSONCodec.decodeValidatedStepDecision(from: accumulator.textJSONBuffer, knownCandidateIDs: knownCandidateIDs)
        }
        let trimmed = accumulator.toolJSONBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return try StepDecisionJSONCodec.decodeValidatedStepDecision(from: trimmed, knownCandidateIDs: knownCandidateIDs)
        }
        if let objectData = accumulator.toolObjectJSONData, let raw = String(data: objectData, encoding: .utf8) {
            return try StepDecisionJSONCodec.decodeValidatedStepDecision(from: raw, knownCandidateIDs: knownCandidateIDs)
        }
        throw ProviderError.invalidStructuredOutput("Anthropic tool_use block contained empty input.")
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
}
