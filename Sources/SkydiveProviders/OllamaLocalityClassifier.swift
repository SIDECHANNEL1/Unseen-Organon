import CoreFoundation
import Foundation
import SkydiveCore

/// Fail-closed locality classifier for Ollama endpoints (`DESIGN.md` §3.5.3, `M1_PLAN.md` §2.5, §4.1 WS-8).
///
/// Inspects both the model tag and `GET /api/tags` + `POST /api/show`:
/// 1. Any `-cloud`, `:cloud`, or `:*-cloud` model tag -> `.externalOllamaCloud` (`External: Ollama Cloud`).
/// 2. `size == 0`, missing/empty local weight digest, or `remote_host` / `remote_model` metadata -> `.externalOllamaCloud`.
/// 3. Non-loopback origin, timeout, HTTP/network failure, missing model, or malformed/unexpected JSON schema ->
///    fail-closed `.externalUnverifiedRoute` (`External: Unverified Ollama Route`), requiring explicit user acknowledgement.
public struct OllamaLocalityClassifier: OllamaLocalityClassifying, Sendable {
    public static let defaultRequestTimeoutSeconds: TimeInterval = 3.0

    private static let placeholderDigests: Set<String> = [
        "-",
        "none",
        "null",
        "cloud",
        "remote",
        "unknown"
    ]

    private static let remoteMetadataKeys: [String] = [
        "remote_host",
        "remote_model",
        "remoteHost",
        "remoteModel",
        "remote_url",
        "remoteURL"
    ]

    private let transport: (any HTTPTransport)?
    private let requestTimeoutSeconds: TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    public init(
        transport: (any HTTPTransport)? = nil,
        requestTimeoutSeconds: TimeInterval = OllamaLocalityClassifier.defaultRequestTimeoutSeconds,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            if seconds > 0 {
                try await Task.sleep(for: .seconds(seconds))
            }
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.requestTimeoutSeconds = max(0.1, requestTimeoutSeconds)
        self.sleep = sleep
        self.now = now
    }

    /// Evaluates whether an Ollama model tag designates a cloud-relayed model (`-cloud`, `:cloud`, `:*-cloud`).
    public static func isCloudModelTag(_ rawTag: String) -> Bool {
        let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else {
            return false
        }

        let tagBeforeDigest = String(trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        for candidate in [trimmed, tagBeforeDigest] where !candidate.isEmpty {
            if candidate == "cloud" || candidate.hasSuffix("-cloud") || candidate.hasSuffix(":cloud") {
                return true
            }
            if let colonIndex = candidate.firstIndex(of: ":") {
                let modelName = String(candidate[..<colonIndex])
                let tagPart = String(candidate[candidate.index(after: colonIndex)...])
                if modelName == "cloud" || modelName.hasSuffix("-cloud") {
                    return true
                }
                if tagPart == "cloud"
                    || tagPart.hasSuffix("-cloud")
                    || tagPart.hasPrefix("cloud-")
                    || tagPart.contains("-cloud-") {
                    return true
                }
            }
        }

        return false
    }

    public func classify(baseURL: URL, modelTag: String) async -> OllamaLocalityStatus {
        let trimmedTag = modelTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTag.isEmpty else {
            return .externalUnverifiedRoute(reason: "Ollama model identifier is empty.")
        }

        if Self.isCloudModelTag(trimmedTag) {
            return .externalOllamaCloud(
                reason: "Model tag '\(trimmedTag)' designates an Ollama Cloud route."
            )
        }

        guard let pinnedOrigin = CanonicalOrigin(url: baseURL),
              pinnedOrigin.scheme == "http" || pinnedOrigin.scheme == "https" else {
            return .externalUnverifiedRoute(reason: "Invalid Ollama base URL.")
        }

        if let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
           components.user != nil || components.password != nil {
            return .externalUnverifiedRoute(reason: "Credentials in Ollama base URL userinfo are prohibited.")
        }

        guard LocalRuntimePresets.isLoopbackOrigin(pinnedOrigin) else {
            return .externalUnverifiedRoute(
                reason: "Ollama endpoint origin '\(pinnedOrigin.originString)' is not a local loopback address."
            )
        }

        guard let tagsURL = Self.resolveMetadataURL(baseURL: baseURL, endpointSuffix: "/api/tags"),
              let showURL = Self.resolveMetadataURL(baseURL: baseURL, endpointSuffix: "/api/show") else {
            return .externalUnverifiedRoute(reason: "Unable to resolve Ollama /api/tags and /api/show URLs.")
        }

        let resolvedTransport = transport ?? Self.makeTimedTransport(
            pinnedOrigin: pinnedOrigin,
            timeoutSeconds: requestTimeoutSeconds
        )
        let httpClient = OriginPinnedHTTPClient(
            pinnedOrigin: pinnedOrigin,
            transport: resolvedTransport,
            sleep: sleep,
            now: now
        )

        // Step 1: GET /api/tags
        var tagsRequest = URLRequest(url: tagsURL)
        tagsRequest.httpMethod = "GET"
        tagsRequest.timeoutInterval = requestTimeoutSeconds
        tagsRequest.setValue("application/json", forHTTPHeaderField: "Accept")

        let tagsResponse: HTTPResponseData
        do {
            tagsResponse = try await httpClient.send(tagsRequest)
        } catch {
            return .externalUnverifiedRoute(
                reason: "Ollama /api/tags lookup failed: \(Self.describeError(error))"
            )
        }

        let tagsEvaluation = Self.evaluateTagsResponseBody(tagsResponse.body, requestedTag: trimmedTag)
        let verifiedTagsDigest: String
        switch tagsEvaluation {
        case .localCandidate(let digest):
            verifiedTagsDigest = digest
        case .rejected(let status):
            return status
        }

        // Step 2: POST /api/show
        let showBodyData: Data
        do {
            showBodyData = try JSONSerialization.data(
                withJSONObject: [
                    "model": trimmedTag,
                    "name": trimmedTag
                ],
                options: [.sortedKeys]
            )
        } catch {
            return .externalUnverifiedRoute(reason: "Failed to encode Ollama /api/show request body.")
        }

        var showRequest = URLRequest(url: showURL)
        showRequest.httpMethod = "POST"
        showRequest.timeoutInterval = requestTimeoutSeconds
        showRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        showRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        showRequest.httpBody = showBodyData

        let showResponse: HTTPResponseData
        do {
            showResponse = try await httpClient.send(showRequest)
        } catch {
            return .externalUnverifiedRoute(
                reason: "Ollama /api/show lookup failed: \(Self.describeError(error))"
            )
        }

        return Self.evaluateShowResponseBody(
            showResponse.body,
            expectedDigest: verifiedTagsDigest
        )
    }

    // MARK: - URL & Transport Helpers

    static func resolveMetadataURL(baseURL: URL, endpointSuffix: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }

        components.query = nil
        components.fragment = nil

        var path = components.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/" {
            path = ""
        }

        let knownOpenAISuffixes = [
            "/v1/chat/completions",
            "/v1/responses",
            "/v1/models",
            "/v1",
            "/api/tags",
            "/api/show",
            "/api"
        ]
        for suffix in knownOpenAISuffixes where path.lowercased().hasSuffix(suffix) {
            path = String(path.dropLast(suffix.count))
            break
        }

        components.path = path + endpointSuffix
        return components.url
    }

    private static func makeTimedTransport(
        pinnedOrigin: CanonicalOrigin,
        timeoutSeconds: TimeInterval
    ) -> URLSessionHTTPTransport {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        config.waitsForConnectivity = false
        return URLSessionHTTPTransport(configuration: config, pinnedOrigin: pinnedOrigin)
    }

    // MARK: - Metadata Schema Inspection

    private enum TagsEvaluationResult {
        case localCandidate(digest: String)
        case rejected(OllamaLocalityStatus)
    }

    private static func evaluateTagsResponseBody(
        _ body: Data,
        requestedTag: String
    ) -> TagsEvaluationResult {
        guard !body.isEmpty,
              let rawJSON = try? JSONSerialization.jsonObject(with: body),
              let root = rawJSON as? [String: Any] else {
            return .rejected(.externalUnverifiedRoute(reason: "Malformed JSON in Ollama /api/tags response."))
        }

        if let errorField = root["error"], !(errorField is NSNull) {
            return .rejected(.externalUnverifiedRoute(reason: "Ollama /api/tags returned an error payload."))
        }

        guard let rawModels = root["models"] as? [Any] else {
            return .rejected(.externalUnverifiedRoute(reason: "Missing or invalid 'models' array in Ollama /api/tags."))
        }

        var entries: [[String: Any]] = []
        entries.reserveCapacity(rawModels.count)
        for item in rawModels {
            guard let dict = item as? [String: Any] else {
                return .rejected(.externalUnverifiedRoute(reason: "Malformed model entry in Ollama /api/tags."))
            }
            entries.append(dict)
        }

        guard let matchedEntry = findMatchingModelEntry(in: entries, requestedTag: requestedTag) else {
            return .rejected(
                .externalUnverifiedRoute(
                    reason: "Model '\(requestedTag)' was not found in local Ollama /api/tags inventory."
                )
            )
        }

        for nameKey in ["name", "model"] {
            if let resolvedName = matchedEntry[nameKey] as? String, isCloudModelTag(resolvedName) {
                return .rejected(
                    .externalOllamaCloud(
                        reason: "Ollama /api/tags model '\(resolvedName)' designates an Ollama Cloud route."
                    )
                )
            }
        }

        if let remoteRejection = inspectRemoteFields(in: matchedEntry, context: "/api/tags") {
            return .rejected(remoteRejection)
        }

        if let rawDetails = matchedEntry["details"], !(rawDetails is NSNull) {
            guard let detailsDict = rawDetails as? [String: Any] else {
                return .rejected(.externalUnverifiedRoute(reason: "Malformed 'details' object in Ollama /api/tags."))
            }
            if let detailsRejection = inspectDetailsDictionary(detailsDict, context: "/api/tags") {
                return .rejected(detailsRejection)
            }
        }

        // Validate 'size' (must be present, integer, and > 0).
        guard let rawSize = matchedEntry["size"], !(rawSize is NSNull) else {
            return .rejected(.externalUnverifiedRoute(reason: "Missing 'size' field in Ollama /api/tags."))
        }
        guard let sizeBytes = parseStrictJSONInt64(rawSize) else {
            return .rejected(.externalUnverifiedRoute(reason: "Malformed 'size' field in Ollama /api/tags."))
        }
        guard sizeBytes > 0 else {
            return .rejected(
                .externalOllamaCloud(
                    reason: "Ollama /api/tags reports size == 0 (no local model weights)."
                )
            )
        }

        // Validate 'digest' (missing/empty local weight digest -> External: Ollama Cloud per DESIGN.md §3.5.3).
        guard let rawDigest = matchedEntry["digest"], !(rawDigest is NSNull) else {
            return .rejected(
                .externalOllamaCloud(
                    reason: "Ollama /api/tags metadata is missing a local weight digest."
                )
            )
        }
        guard let digestString = rawDigest as? String else {
            return .rejected(.externalUnverifiedRoute(reason: "Malformed 'digest' field in Ollama /api/tags."))
        }
        guard let normalizedDigest = normalizeValidDigest(digestString) else {
            return .rejected(
                .externalOllamaCloud(
                    reason: "Ollama /api/tags metadata reports an empty or non-local weight digest."
                )
            )
        }

        return .localCandidate(digest: normalizedDigest)
    }

    private static func evaluateShowResponseBody(
        _ body: Data,
        expectedDigest: String
    ) -> OllamaLocalityStatus {
        guard !body.isEmpty,
              let rawJSON = try? JSONSerialization.jsonObject(with: body),
              let root = rawJSON as? [String: Any] else {
            return .externalUnverifiedRoute(reason: "Malformed JSON in Ollama /api/show response.")
        }

        if let errorField = root["error"], !(errorField is NSNull) {
            return .externalUnverifiedRoute(reason: "Ollama /api/show returned an error payload.")
        }

        if let remoteRejection = inspectRemoteFields(in: root, context: "/api/show") {
            return remoteRejection
        }

        var sawRecognizedMetadataSection = false

        if let rawDetails = root["details"], !(rawDetails is NSNull) {
            guard let detailsDict = rawDetails as? [String: Any] else {
                return .externalUnverifiedRoute(reason: "Malformed 'details' object in Ollama /api/show.")
            }
            sawRecognizedMetadataSection = true
            if let detailsRejection = inspectDetailsDictionary(detailsDict, context: "/api/show") {
                return detailsRejection
            }
        }

        if let rawModelInfo = root["model_info"], !(rawModelInfo is NSNull) {
            guard let modelInfoDict = rawModelInfo as? [String: Any] else {
                return .externalUnverifiedRoute(reason: "Malformed 'model_info' object in Ollama /api/show.")
            }
            sawRecognizedMetadataSection = true
            if let infoRejection = inspectRemoteFields(in: modelInfoDict, context: "/api/show model_info") {
                return infoRejection
            }
        }

        if let rawModelfile = root["modelfile"], !(rawModelfile is NSNull) {
            guard let modelfile = rawModelfile as? String else {
                return .externalUnverifiedRoute(reason: "Malformed 'modelfile' field in Ollama /api/show.")
            }
            let trimmedModelfile = modelfile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedModelfile.isEmpty {
                sawRecognizedMetadataSection = true
                if modelfileReferencesRemoteOrigin(trimmedModelfile) {
                    return .externalOllamaCloud(
                        reason: "Ollama /api/show modelfile references a remote origin."
                    )
                }
            }
        }

        if let rawTemplate = root["template"], !(rawTemplate is NSNull) {
            guard let template = rawTemplate as? String else {
                return .externalUnverifiedRoute(reason: "Malformed 'template' field in Ollama /api/show.")
            }
            if !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sawRecognizedMetadataSection = true
            }
        }

        if let rawTensors = root["tensors"], !(rawTensors is NSNull) {
            guard rawTensors is [[String: Any]] else {
                return .externalUnverifiedRoute(reason: "Malformed 'tensors' field in Ollama /api/show.")
            }
            sawRecognizedMetadataSection = true
        }

        if let rawSize = root["size"], !(rawSize is NSNull) {
            guard let sizeBytes = parseStrictJSONInt64(rawSize) else {
                return .externalUnverifiedRoute(reason: "Malformed 'size' field in Ollama /api/show.")
            }
            guard sizeBytes > 0 else {
                return .externalOllamaCloud(
                    reason: "Ollama /api/show reports size == 0 (no local model weights)."
                )
            }
        }

        var finalDigest = expectedDigest
        if let rawDigest = root["digest"] {
            if rawDigest is NSNull {
                return .externalOllamaCloud(
                    reason: "Ollama /api/show metadata reports a null weight digest."
                )
            }
            guard let digestStr = rawDigest as? String else {
                return .externalUnverifiedRoute(reason: "Malformed 'digest' field in Ollama /api/show.")
            }
            guard let normalizedShowDigest = normalizeValidDigest(digestStr) else {
                return .externalOllamaCloud(
                    reason: "Ollama /api/show metadata reports an empty or non-local weight digest."
                )
            }
            if normalizedShowDigest.lowercased() != expectedDigest.lowercased() {
                return .externalUnverifiedRoute(
                    reason: "Digest mismatch between Ollama /api/tags and /api/show."
                )
            }
            sawRecognizedMetadataSection = true
            finalDigest = normalizedShowDigest
        }

        guard sawRecognizedMetadataSection else {
            return .externalUnverifiedRoute(reason: "Unexpected Ollama /api/show response schema.")
        }

        return .verifiedLocal(digest: finalDigest)
    }

    private static func findMatchingModelEntry(
        in entries: [[String: Any]],
        requestedTag: String
    ) -> [String: Any]? {
        let lowerRequested = requestedTag.lowercased()
        let acceptsImplicitLatest = !lowerRequested.contains(":") && !lowerRequested.contains("@")
        let implicitLatestCandidate = acceptsImplicitLatest ? "\(lowerRequested):latest" : nil

        for entry in entries {
            let candidateNames = [entry["name"] as? String, entry["model"] as? String]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }

            for candidate in candidateNames {
                if candidate == lowerRequested {
                    return entry
                }
                if let implicitLatestCandidate, candidate == implicitLatestCandidate {
                    return entry
                }
            }
        }

        return nil
    }

    private static func inspectDetailsDictionary(
        _ details: [String: Any],
        context: String
    ) -> OllamaLocalityStatus? {
        if let remoteStatus = inspectRemoteFields(in: details, context: context) {
            return remoteStatus
        }
        if let format = (details["format"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           format == "cloud" || format == "remote" {
            return .externalOllamaCloud(
                reason: "Ollama \(context) details format '\(format)' designates external weights."
            )
        }
        if let parentModel = details["parent_model"] as? String, isCloudModelTag(parentModel) {
            return .externalOllamaCloud(
                reason: "Ollama \(context) parent_model '\(parentModel)' designates an Ollama Cloud route."
            )
        }
        return nil
    }

    private static func inspectRemoteFields(
        in dictionary: [String: Any],
        context: String
    ) -> OllamaLocalityStatus? {
        for key in remoteMetadataKeys {
            guard let rawValue = dictionary[key], !(rawValue is NSNull) else {
                continue
            }
            guard let stringValue = rawValue as? String else {
                return .externalUnverifiedRoute(
                    reason: "Malformed '\(key)' field in Ollama \(context)."
                )
            }
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return .externalOllamaCloud(
                    reason: "Ollama \(context) reports remote relay field '\(key)'."
                )
            }
        }

        if let rawCloudFlag = dictionary["cloud"], !(rawCloudFlag is NSNull) {
            if let number = rawCloudFlag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                if number.boolValue {
                    return .externalOllamaCloud(reason: "Ollama \(context) reports cloud=true.")
                }
            } else {
                return .externalUnverifiedRoute(reason: "Malformed 'cloud' flag in Ollama \(context).")
            }
        }

        return nil
    }

    private static func modelfileReferencesRemoteOrigin(_ modelfile: String) -> Bool {
        for rawLine in modelfile.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()
            guard lower.hasPrefix("from ") else {
                continue
            }
            let target = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            let lowerTarget = target.lowercased()
            if lowerTarget.hasPrefix("http://") || lowerTarget.hasPrefix("https://") || isCloudModelTag(target) {
                return true
            }
        }
        return false
    }

    private static func parseStrictJSONInt64(_ rawValue: Any) -> Int64? {
        guard let number = rawValue as? NSNumber else {
            return nil
        }
        // Reject JSON booleans (`true` / `false`), which Objective-C bridges as NSNumber.
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite,
              doubleValue.rounded(.towardZero) == doubleValue,
              doubleValue >= Double(Int64.min),
              doubleValue <= Double(Int64.max) else {
            return nil
        }
        return number.int64Value
    }

    private static func normalizeValidDigest(_ rawDigest: String) -> String? {
        let trimmed = rawDigest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        if placeholderDigests.contains(trimmed.lowercased()) {
            return nil
        }
        guard trimmed.count >= 6 else {
            return nil
        }
        return trimmed
    }

    private static func describeError(_ error: any Error) -> String {
        if let providerError = error as? ProviderError {
            switch providerError {
            case .authRequired:
                return "authentication required"
            case .quotaOrRateLimited:
                return "rate limited"
            case .crossOriginRedirectRefused(let fromOrigin, let toOrigin, let statusCode):
                return "refused cross-origin HTTP \(statusCode) redirect from \(fromOrigin) to \(toOrigin)"
            case .networkError(let detail):
                return detail
            case .modelUnavailable(let reason):
                return "model unavailable (\(reason.rawValue))"
            case .invalidStructuredOutput(let detail):
                return detail
            case .cancelled:
                return "request cancelled"
            }
        }
        return String(describing: error)
    }
}
