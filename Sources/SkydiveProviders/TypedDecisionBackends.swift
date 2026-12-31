import Foundation
import SkydiveCore

/// Strict wire codec for closed-set `TypedDecisionBackend` HTTP requests and responses.
///
/// Crucially, `encodeRequestBody` strips every `DecisionOption.action` so the model
/// never sees tool names, action kinds, screen coordinates, or credentials.
public enum TypedDecisionHTTPCodec: Sendable {
    public static func encodeRequestBody(_ request: TypedDecisionRequest, modelID: String) throws -> Data {
        let encodedQuestions: [[String: Any]] = request.questions.map { question in
            switch question {
            case .choice(let id, let instructions, let options):
                return [
                    "type": "choice",
                    "id": id,
                    "instructions": instructions,
                    "options": options.map { option -> [String: Any] in
                        [
                            "id": option.id,
                            "description": option.description,
                            "isAbstain": option.isAbstain,
                            "isReobserve": option.isReobserve
                        ]
                    }
                ]
            case .score(let id, let instructions, let levels):
                return ["type": "score", "id": id, "instructions": instructions, "levels": levels]
            case .noul(let id, let instructions):
                return ["type": "noul", "id": id, "instructions": instructions]
            }
        }
        var payload: [String: Any] = [
            "model": modelID,
            "request_id": request.requestID.uuidString.lowercased(),
            "snapshot_epoch": request.snapshotEpoch,
            "state": request.state,
            "questions": encodedQuestions
        ]
        if let maxLatencyMs = request.maxLatencyMs, maxLatencyMs > 0 {
            payload["max_latency_ms"] = maxLatencyMs
        }
        do { return try JSONSerialization.data(withJSONObject: payload, options: []) }
        catch { throw ProviderError.networkError("Failed to encode typed decision request body.") }
    }

    public static func decodeResponse(
        data: Data,
        expectedRequest: TypedDecisionRequest
    ) throws -> TypedDecisionResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.invalidStructuredOutput("Typed decision response is not a JSON object.")
        }
        let root = (obj["result"] as? [String: Any]) ?? obj
        guard let rawReqID = root["request_id"] as? String,
              rawReqID.lowercased() == expectedRequest.requestID.uuidString.lowercased() else {
            throw ProviderError.invalidStructuredOutput("Typed decision request_id missing or mismatched.")
        }

        let allowedOptionIDs = collectOptionIDs(in: expectedRequest.questions)
        let abstained: Bool
        if let rawAbstained = root["abstained"] {
            guard let strictAbstained = strictBool(rawAbstained) else {
                return TypedDecisionResult(
                    requestID: expectedRequest.requestID, chosenOptionID: nil,
                    confidence: 0, probabilities: [:], abstained: true, reason: "invalid_abstained_flag"
                )
            }
            abstained = strictAbstained
        } else {
            abstained = false
        }
        func parseChosenField(_ raw: Any?) -> (present: Bool, valid: Bool, value: String?) {
            guard let raw else { return (false, true, nil) }
            if raw is NSNull { return (true, true, nil) }
            guard let str = raw as? String else { return (true, false, nil) }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return (true, true, trimmed.isEmpty ? nil : trimmed)
        }
        let snakeChosen = parseChosenField(root["chosen_option_id"])
        let camelChosen = parseChosenField(root["chosenOptionID"])
        if !snakeChosen.valid || !camelChosen.valid {
            return TypedDecisionResult(
                requestID: expectedRequest.requestID, chosenOptionID: nil,
                confidence: 0, probabilities: [:], abstained: true, reason: "unknown_option_id_rejected"
            )
        }
        if snakeChosen.present && camelChosen.present && snakeChosen.value != camelChosen.value {
            return TypedDecisionResult(
                requestID: expectedRequest.requestID, chosenOptionID: nil,
                confidence: 0, probabilities: [:], abstained: true, reason: "conflicting_chosen_option_id"
            )
        }
        let normalizedChosen = snakeChosen.value ?? camelChosen.value
        let finalChosen: String?
        if let normalizedChosen, !normalizedChosen.isEmpty {
            guard allowedOptionIDs.contains(normalizedChosen) else {
                return TypedDecisionResult(
                    requestID: expectedRequest.requestID,
                    chosenOptionID: nil,
                    confidence: 0,
                    probabilities: [:],
                    abstained: true,
                    reason: "unknown_option_id_rejected"
                )
            }
            finalChosen = normalizedChosen
        } else {
            finalChosen = nil
        }

        var validatedProbabilities: [String: Double] = [:]
        if let rawProbsField = root["probabilities"] {
            guard let rawProbs = rawProbsField as? [String: Any] else {
                return TypedDecisionResult(
                    requestID: expectedRequest.requestID, chosenOptionID: nil,
                    confidence: 0, probabilities: [:], abstained: true, reason: "invalid_probability_distribution"
                )
            }
            for (key, value) in rawProbs {
                guard allowedOptionIDs.contains(key), let num = strictFiniteDouble(value), num >= 0.0, num <= 1.0 else {
                    return TypedDecisionResult(
                        requestID: expectedRequest.requestID,
                        chosenOptionID: nil,
                        confidence: 0,
                        probabilities: [:],
                        abstained: true,
                        reason: "invalid_probability_distribution"
                    )
                }
                validatedProbabilities[key] = num
            }
        }

        var confidence: Double?
        if let rawConfidence = root["confidence"] {
            guard let parsed = strictFiniteDouble(rawConfidence), parsed >= 0.0, parsed <= 1.0 else {
                return TypedDecisionResult(
                    requestID: expectedRequest.requestID,
                    chosenOptionID: nil,
                    confidence: 0,
                    probabilities: validatedProbabilities,
                    abstained: true,
                    reason: "invalid_confidence"
                )
            }
            confidence = parsed
        } else if let finalChosen, let derived = validatedProbabilities[finalChosen] {
            confidence = derived
        }

        let effectiveAbstain = abstained || finalChosen == nil
        let rawReason = (root["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return TypedDecisionResult(
            requestID: expectedRequest.requestID,
            chosenOptionID: effectiveAbstain ? nil : finalChosen,
            confidence: confidence,
            probabilities: validatedProbabilities,
            abstained: effectiveAbstain,
            reason: (rawReason?.isEmpty == false) ? String(rawReason!.prefix(200)) : nil
        )
    }

    private static func collectOptionIDs(in questions: [TypedQuestion]) -> Set<String> {
        var ids = Set<String>()
        for question in questions {
            if case .choice(_, _, let options) = question {
                for option in options { ids.insert(option.id) }
            }
        }
        return ids
    }

    private static func strictBool(_ raw: Any?) -> Bool? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    private static func strictFiniteDouble(_ raw: Any?) -> Double? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let value = num.doubleValue
        return value.isFinite ? value : nil
    }
}

/// Loopback-only local `TypedDecisionBackend` (`local-jev`, `d1`, `Laya-MLX` local servers).
/// Guarantees zero external bytes by rejecting non-loopback hosts, userinfo, queries, and redirects.
public actor LocalLoopbackDecisionBackend: TypedDecisionBackend {
    public nonisolated let id: BackendID
    private let configuration: EndpointConfiguration
    private let transport: any HTTPTransport
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    public init(
        configuration: EndpointConfiguration,
        backendID: BackendID? = nil,
        transport: (any HTTPTransport)? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = backendID ?? .openAICompatible(endpointID: configuration.id)
        self.configuration = configuration
        self.transport = transport ?? URLSessionHTTPTransport(pinnedOrigin: Self.validatedLoopbackOrigin(from: configuration))
        self.sleep = sleep
        self.now = now
    }

    public static func validatedLoopbackOrigin(from configuration: EndpointConfiguration) -> CanonicalOrigin? {
        let trimmed = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let origin = configuration.canonicalOrigin,
              origin.scheme == "http" || origin.scheme == "https",
              isLoopbackHost(origin.host) else {
            return nil
        }
        return origin
    }

    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    public func capabilities() async -> TypedDecisionCapabilities {
        TypedDecisionCapabilities(
            supportsChoice: true, supportsScore: true, supportsNoul: true,
            maxImagesPerRequest: 0, acceptsVideo: false, acceptsVisionTokenDeltas: false,
            supportsAbstain: true, isLocalWeights: true, typicalLatencyMs: 45, maxStateTokens: 8_192
        )
    }

    public func decideTyped(
        _ request: TypedDecisionRequest,
        abortToken: AbortToken
    ) async throws -> TypedDecisionResult {
        try abortToken.throwIfAborted()
        guard let origin = Self.validatedLoopbackOrigin(from: configuration),
              let endpointURL = Self.resolveEndpointURL(from: configuration, defaultPath: "/v1/decide") else {
            throw ProviderError.networkError("Local decision backend requires a valid loopback origin.")
        }
        let modelID = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else { throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid) }
        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = try TypedDecisionHTTPCodec.encodeRequestBody(request, modelID: modelID)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let client = OriginPinnedHTTPClient(pinnedOrigin: origin, transport: transport, sleep: sleep, now: now)
        let response = try await client.send(urlRequest, bearerToken: nil, additionalRedactedSecrets: [], abortToken: abortToken)
        try abortToken.throwIfAborted()
        return try TypedDecisionHTTPCodec.decodeResponse(data: response.body, expectedRequest: request)
    }

    fileprivate static func resolveEndpointURL(from config: EndpointConfiguration, defaultPath: String) -> URL? {
        guard let origin = config.canonicalOrigin,
              let components = URLComponents(string: config.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        var normalized = components
        var path = normalized.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty || path == "/" { normalized.path = defaultPath }
        let url = normalized.url
        return (url.flatMap { CanonicalOrigin(url: $0) } == origin) ? url : nil
    }
}

/// Opt-in hosted TypeSafe Jev Selector backend (`https://api.typesafe.ai/v1/systemone`).
/// Transmits text candidate tables ONLY — never screenshots, tool names, or credentials.
public actor TypeSafeJevBackend: TypedDecisionBackend {
    public static let pinnedOrigin = CanonicalOrigin(scheme: "https", host: "api.typesafe.ai", port: 443)
    public static let endpointURL = URL(string: "https://api.typesafe.ai/v1/systemone")!

    public nonisolated let id: BackendID
    private let modelID: String
    private let transport: any HTTPTransport
    private let apiKeyProvider: @Sendable () async throws -> String?
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    public init(
        endpointID: UUID = UUID(),
        modelID: String = "jev-1.16",
        transport: (any HTTPTransport)? = nil,
        apiKeyProvider: @escaping @Sendable () async throws -> String? = { nil },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = .openAICompatible(endpointID: endpointID)
        self.modelID = modelID
        self.transport = transport ?? URLSessionHTTPTransport(pinnedOrigin: Self.pinnedOrigin)
        self.apiKeyProvider = apiKeyProvider
        self.sleep = sleep
        self.now = now
    }

    public func capabilities() async -> TypedDecisionCapabilities {
        TypedDecisionCapabilities(
            supportsChoice: true, supportsScore: true, supportsNoul: true,
            maxImagesPerRequest: 0, acceptsVideo: false, acceptsVisionTokenDeltas: false,
            supportsAbstain: true, isLocalWeights: false, typicalLatencyMs: 500, maxStateTokens: 32_768
        )
    }

    public func decideTyped(
        _ request: TypedDecisionRequest,
        abortToken: AbortToken
    ) async throws -> TypedDecisionResult {
        try abortToken.throwIfAborted()
        let rawKey: String?
        do { rawKey = try await apiKeyProvider() }
        catch is CancellationError { throw ProviderError.cancelled }
        catch let err as ProviderError where err == .cancelled { throw ProviderError.cancelled }
        catch { throw ProviderError.authRequired }
        let key = rawKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { throw ProviderError.authRequired }
        var urlRequest = URLRequest(url: Self.endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = try TypedDecisionHTTPCodec.encodeRequestBody(request, modelID: modelID)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let client = OriginPinnedHTTPClient(
            pinnedOrigin: Self.pinnedOrigin, transport: transport, sleep: sleep, now: now, redactedSecrets: [key]
        )
        let response = try await client.send(urlRequest, bearerToken: key, additionalRedactedSecrets: [key], abortToken: abortToken)
        try abortToken.throwIfAborted()
        return try TypedDecisionHTTPCodec.decodeResponse(data: response.body, expectedRequest: request)
    }
}

/// Opt-in Cloudflare Clef / Clef 2 hosted Selector backend on Workers AI (`api.cloudflare.com`).
/// Transmits text candidate tables only by default; strictly pins origin and validates accountID.
public actor CloudflareClefBackend: TypedDecisionBackend {
    public static let pinnedOrigin = CanonicalOrigin(scheme: "https", host: "api.cloudflare.com", port: 443)

    public nonisolated let id: BackendID
    private let accountID: String
    private let modelID: String
    private let transport: any HTTPTransport
    private let apiTokenProvider: @Sendable () async throws -> String?
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    public init(
        endpointID: UUID = UUID(),
        accountID: String,
        modelID: String = "@cf/cloudflare/clef-2",
        transport: (any HTTPTransport)? = nil,
        apiTokenProvider: @escaping @Sendable () async throws -> String? = { nil },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = .openAICompatible(endpointID: endpointID)
        self.accountID = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transport = transport ?? URLSessionHTTPTransport(pinnedOrigin: Self.pinnedOrigin)
        self.apiTokenProvider = apiTokenProvider
        self.sleep = sleep
        self.now = now
    }

    public static func isValidAccountID(_ raw: String) -> Bool {
        !raw.isEmpty && raw.count <= 64 && raw.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
        }
    }

    public func capabilities() async -> TypedDecisionCapabilities {
        TypedDecisionCapabilities(
            supportsChoice: true, supportsScore: true, supportsNoul: true,
            maxImagesPerRequest: 0, acceptsVideo: false, acceptsVisionTokenDeltas: false,
            supportsAbstain: true, isLocalWeights: false, typicalLatencyMs: 120, maxStateTokens: 65_536
        )
    }

    public func decideTyped(
        _ request: TypedDecisionRequest,
        abortToken: AbortToken
    ) async throws -> TypedDecisionResult {
        try abortToken.throwIfAborted()
        guard Self.isValidAccountID(accountID), !modelID.isEmpty,
              let url = URL(string: "https://api.cloudflare.com/client/v4/accounts/\(accountID)/ai/run/\(modelID)"),
              CanonicalOrigin(url: url) == Self.pinnedOrigin else {
            throw ProviderError.networkError("Invalid Cloudflare Workers AI account ID or model ID.")
        }
        let rawToken: String?
        do { rawToken = try await apiTokenProvider() }
        catch is CancellationError { throw ProviderError.cancelled }
        catch let err as ProviderError where err == .cancelled { throw ProviderError.cancelled }
        catch { throw ProviderError.authRequired }
        let token = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else { throw ProviderError.authRequired }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = try TypedDecisionHTTPCodec.encodeRequestBody(request, modelID: modelID)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let client = OriginPinnedHTTPClient(
            pinnedOrigin: Self.pinnedOrigin, transport: transport, sleep: sleep, now: now, redactedSecrets: [token]
        )
        let response = try await client.send(urlRequest, bearerToken: token, additionalRedactedSecrets: [token], abortToken: abortToken)
        try abortToken.throwIfAborted()
        return try TypedDecisionHTTPCodec.decodeResponse(data: response.body, expectedRequest: request)
    }
}
