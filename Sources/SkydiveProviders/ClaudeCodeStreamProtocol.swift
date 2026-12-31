import Foundation
import SkydiveCore

public enum ClaudeAuthStatusOutcome: Sendable, Equatable {
    case signedIn(accountSummary: String?)
    case signedOut
    case invalid(String)
}

public enum ClaudeStreamEvent: Sendable {
    case systemInit(
        tools: [String],
        mcpServerCount: Int,
        hasToolsField: Bool,
        hasMCPServersField: Bool,
        hasNonStringToolEntry: Bool,
        apiKeySource: String?,
        authMethod: String?,
        model: String?
    )
    case streamToolUseStart(name: String)
    case streamPartialJSONDelta(String)
    case streamTextDelta(String)
    case rateLimitEvent(status: String?, retryAfterSeconds: TimeInterval?)
    case assistantMessage(
        structuredOutputData: Data?,
        forbiddenToolNames: [String],
        text: String?,
        errorCode: String?,
        isAPIError: Bool,
        inputTokens: Int?
    )
    case result(
        isError: Bool,
        subtype: String?,
        structuredOutputData: Data?,
        resultText: String?,
        errorMessages: [String],
        apiErrorStatus: Int?,
        inputTokens: Int?
    )
    case ignored
}

public enum ClaudeCodeStreamProtocol: Sendable {
    public static let allowedToolName = "StructuredOutput"
    private static let allowedAuthMethods: Set<String> = [
        "claude.ai",
        "oauth",
        "subscription",
        "claude_ai"
    ]

    public static func buildTurnArguments(
        model: String,
        systemPrompt: String,
        schemaJSON: String
    ) -> [String] {
        [
            "--restricted",
            "--tools", "",
            "--disallowedTools", "mcp__*",
            "--strict-mcp-config",
            "--mcp-config", "{\"mcpServers\":{}}",
            "--settings", "{\"disableAllHooks\":true}",
            "--setting-sources", "",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--permission-prompts", "none",
            "-p",
            "--verbose",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--include-partial-messages",
            "--json-schema", schemaJSON,
            "--model", model,
            "--system-prompt", systemPrompt
        ]
    }

    public static func encodeUserMessageLine(text: String, roiImagePNG: Data?) throws -> String {
        var contentBlocks: [[String: Any]] = [["type": "text", "text": text]]
        if let roiImagePNG, !roiImagePNG.isEmpty {
            contentBlocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/png",
                    "data": roiImagePNG.base64EncodedString()
                ]
            ])
        }
        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": contentBlocks
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let line = String(data: data, encoding: .utf8) else {
            throw ProviderError.networkError("Failed to encode Claude stream-json user message.")
        }
        return line
    }

    /// Parses `claude auth status` JSON output regardless of exit code (CLI exits 1 when signed out).
    public static func parseAuthStatusJSON(stdout: String, stderr: String, exitCode: Int32) -> ClaudeAuthStatusOutcome {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let errText = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .invalid(errText.isEmpty ? "claude auth status returned non-JSON output (exit \(exitCode))." : errText)
        }
        guard let loggedIn = root["loggedIn"] as? Bool else {
            return .invalid("claude auth status JSON is missing 'loggedIn'.")
        }
        if !loggedIn {
            return .signedOut
        }
        if let rawMethod = root["authMethod"], !(rawMethod is NSNull), !(rawMethod is String) {
            return .invalid("claude auth status 'authMethod' must be a string.")
        }
        if let rawSource = root["apiKeySource"], !(rawSource is NSNull), !(rawSource is String) {
            return .invalid("claude auth status 'apiKeySource' must be a string.")
        }
        let authMethod = (root["authMethod"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKeySource = (root["apiKeySource"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let violation = billingSourceViolation(
            authMethod: authMethod,
            apiKeySource: apiKeySource,
            requireAuthMethod: true
        ) {
            return .invalid(violation)
        }
        let email = (root["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subType = (root["subscriptionType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = [email, subType, authMethod].compactMap { $0 }.filter { !$0.isEmpty }
        let summary = parts.isEmpty ? "Claude Subscription" : parts.joined(separator: " ")
        return .signedIn(accountSummary: summary)
    }

    public static func validateInitContainment(
        tools: [String],
        mcpServerCount: Int,
        hasToolsField: Bool,
        hasMCPServersField: Bool,
        hasNonStringToolEntry: Bool = false,
        apiKeySource: String? = nil,
        authMethod: String? = nil
    ) -> String? {
        guard hasMCPServersField else {
            return "system/init event is missing mcp_servers field."
        }
        guard mcpServerCount == 0 else {
            return "system/init reported \(mcpServerCount) active MCP server(s); expected 0."
        }
        guard hasToolsField else {
            return "system/init event is missing tools field."
        }
        if hasNonStringToolEntry {
            return "system/init tools array contains a non-string entry."
        }
        for tool in tools where tool != allowedToolName {
            return "system/init exposed disallowed tool '\(tool)'."
        }
        if let violation = billingSourceViolation(
            authMethod: authMethod,
            apiKeySource: apiKeySource,
            requireAuthMethod: false
        ) {
            return violation
        }
        return nil
    }

    private static let maxRetryAfterSeconds: TimeInterval = 315_360_000_000

    private static func validatedRetryDelta(_ delta: TimeInterval) -> TimeInterval? {
        guard delta.isFinite else { return nil }
        let clamped = max(0, delta)
        return clamped <= maxRetryAfterSeconds ? clamped : nil
    }

    public static func parseRetryAfterSeconds(from rawResetsAt: Any?, now: Date = Date()) -> TimeInterval? {
        guard let rawResetsAt, !(rawResetsAt is NSNull) else { return nil }
        if let number = rawResetsAt as? NSNumber {
            let value = number.doubleValue
            guard value.isFinite, value > 0 else { return nil }
            let epochSeconds = value > 1_000_000_000_000 ? (value / 1000.0) : value
            return validatedRetryDelta(epochSeconds - now.timeIntervalSince1970)
        }
        if let text = rawResetsAt as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let numeric = Double(trimmed), numeric.isFinite, numeric > 0 {
                let epochSeconds = numeric > 1_000_000_000_000 ? (numeric / 1000.0) : numeric
                return validatedRetryDelta(epochSeconds - now.timeIntervalSince1970)
            }
            let fractionalFormatter = ISO8601DateFormatter()
            fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let parsed = fractionalFormatter.date(from: trimmed) {
                return validatedRetryDelta(parsed.timeIntervalSince(now))
            }
            let standardFormatter = ISO8601DateFormatter()
            standardFormatter.formatOptions = [.withInternetDateTime]
            if let parsed = standardFormatter.date(from: trimmed) {
                return validatedRetryDelta(parsed.timeIntervalSince(now))
            }
        }
        return nil
    }

    public static func parseStreamLine(_ line: String, now: Date = Date()) -> ClaudeStreamEvent {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = root["type"] as? String else {
            return .ignored
        }

        if type == "system", (root["subtype"] as? String) == "init" {
            let rawTools = root["tools"] as? [Any]
            let hasTools = (rawTools != nil)
            var tools: [String] = []
            var hasNonStringTool = false
            if let rawTools {
                for entry in rawTools {
                    if let name = entry as? String {
                        tools.append(name)
                    } else {
                        hasNonStringTool = true
                    }
                }
            }
            let hasMCP = root["mcp_servers"] is [Any]
            let mcpCount = (root["mcp_servers"] as? [Any])?.count ?? 0
            let parsedAPIKeySource: String?
            if let raw = root["apiKeySource"], !(raw is NSNull) {
                parsedAPIKeySource = (raw as? String) ?? "<non-string>"
            } else {
                parsedAPIKeySource = nil
            }
            let parsedAuthMethod: String?
            if let raw = root["authMethod"], !(raw is NSNull) {
                parsedAuthMethod = (raw as? String) ?? "<non-string>"
            } else {
                parsedAuthMethod = nil
            }
            return .systemInit(
                tools: tools,
                mcpServerCount: mcpCount,
                hasToolsField: hasTools,
                hasMCPServersField: hasMCP,
                hasNonStringToolEntry: hasNonStringTool,
                apiKeySource: parsedAPIKeySource,
                authMethod: parsedAuthMethod,
                model: root["model"] as? String
            )
        }

        if type == "rate_limit_event" {
            let info = (root["rate_limit_info"] as? [String: Any]) ?? root
            let status = info["status"] as? String
            let resetsAt = info["resetsAt"] ?? info["resets_at"]
            let retryAfter = parseRetryAfterSeconds(from: resetsAt, now: now)
            return .rateLimitEvent(status: status, retryAfterSeconds: retryAfter)
        }

        if type == "stream_event", let event = root["event"] as? [String: Any],
           let eventType = event["type"] as? String {
            if eventType == "content_block_start", let block = event["content_block"] as? [String: Any] {
                let blockType = block["type"] as? String
                if blockType == "server_tool_use" {
                    let rawName = (block["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return .streamToolUseStart(name: "server_tool_use:\(rawName.isEmpty ? "<unnamed>" : rawName)")
                }
                if blockType == "tool_use" {
                    if let name = block["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return .streamToolUseStart(name: name)
                    }
                    return .streamToolUseStart(name: "<unnamed>")
                }
            }
            if eventType == "content_block_delta", let delta = event["delta"] as? [String: Any] {
                let deltaType = delta["type"] as? String
                if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                    return .streamPartialJSONDelta(partial)
                }
                if deltaType == "text_delta", let text = delta["text"] as? String {
                    return .streamTextDelta(text)
                }
            }
            return .ignored
        }

        if type == "assistant" {
            let msg = root["message"] as? [String: Any]
            let content = (msg?["content"] as? [Any]) ?? []
            var forbiddenTools: [String] = []
            var structuredData: Data?
            var textParts: [String] = []
            for rawBlock in content {
                guard let block = rawBlock as? [String: Any] else { continue }
                let blockType = block["type"] as? String
                if blockType == "server_tool_use" {
                    let rawName = (block["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    forbiddenTools.append("server_tool_use:\(rawName.isEmpty ? "<unnamed>" : rawName)")
                } else if blockType == "tool_use" {
                    if let name = block["name"] as? String, name == allowedToolName {
                        if let input = block["input"], JSONSerialization.isValidJSONObject(input) {
                            structuredData = try? JSONSerialization.data(withJSONObject: input, options: [])
                        }
                    } else {
                        let rawName = (block["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        forbiddenTools.append(rawName.isEmpty ? "<unnamed>" : rawName)
                    }
                } else if blockType == "text", let text = block["text"] as? String, !text.isEmpty {
                    textParts.append(text)
                }
            }
            let usage = msg?["usage"] as? [String: Any]
            let inputTokens = usage?["input_tokens"] as? Int
            let errorCode = root["error"] as? String
            let isAPIError = (root["is_api_error_message"] as? Bool) ?? false
            return .assistantMessage(
                structuredOutputData: structuredData,
                forbiddenToolNames: forbiddenTools,
                text: textParts.isEmpty ? nil : textParts.joined(),
                errorCode: errorCode,
                isAPIError: isAPIError,
                inputTokens: inputTokens
            )
        }

        if type == "result" {
            let isError = (root["is_error"] as? Bool) ?? false
            let subtype = root["subtype"] as? String
            var structuredData: Data?
            if let so = root["structured_output"], !(so is NSNull), JSONSerialization.isValidJSONObject(so) {
                structuredData = try? JSONSerialization.data(withJSONObject: so, options: [])
            }
            let resultText = root["result"] as? String
            let errors = (root["errors"] as? [String]) ?? []
            let apiStatus = root["api_error_status"] as? Int
            let usage = root["usage"] as? [String: Any]
            let inputTokens = usage?["input_tokens"] as? Int
            return .result(
                isError: isError,
                subtype: subtype,
                structuredOutputData: structuredData,
                resultText: resultText,
                errorMessages: errors,
                apiErrorStatus: apiStatus,
                inputTokens: inputTokens
            )
        }

        return .ignored
    }

    public static func mapErrorToProviderError(
        errorCode: String?,
        resultText: String?,
        errorMessages: [String],
        apiErrorStatus: Int?
    ) -> ProviderError {
        if apiErrorStatus == 429 || apiErrorStatus == 529 {
            return .quotaOrRateLimited(retryAfterSeconds: nil)
        }
        if apiErrorStatus == 401 {
            return .authRequired
        }
        let combined = ([errorCode ?? "", resultText ?? ""] + errorMessages).joined(separator: " ").lowercased()
        let quotaKeywords = [
            "5-hour", "5 hour", "weekly", "rate_limit", "rate limit",
            "usage limit", "limit reached", "quota", "overloaded", "too many requests", "429"
        ]
        if quotaKeywords.contains(where: { combined.contains($0) }) {
            return .quotaOrRateLimited(retryAfterSeconds: nil)
        }
        let authKeywords = [
            "authentication_failed", "not logged in", "please run /login",
            "unauthorized", "invalid_api_key", "login required", "401"
        ]
        if authKeywords.contains(where: { combined.contains($0) }) {
            return .authRequired
        }
        let cleaned = ([resultText] + errorMessages.map { Optional($0) })
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "Claude Code CLI error."
        return .networkError(cleaned)
    }

    public static func extractVerificationURLAndCode(from text: String) -> (url: String?, code: String?) {
        var foundURL: String?
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in detector.matches(in: text, options: [], range: range) {
                if let url = match.url, url.scheme?.lowercased() == "https" {
                    foundURL = url.absoluteString
                    break
                }
            }
        }
        var foundCode: String?
        if let regex = try? NSRegularExpression(pattern: "\\b([A-Z0-9]{4}-[A-Z0-9]{4,5})\\b"),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
           let codeRange = Range(match.range(at: 1), in: text) {
            foundCode = String(text[codeRange])
        }
        return (foundURL, foundCode)
    }

    private static func billingSourceViolation(
        authMethod: String?,
        apiKeySource: String?,
        requireAuthMethod: Bool
    ) -> String? {
        let normalizedAuth = authMethod?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if normalizedAuth.isEmpty {
            if requireAuthMethod {
                return "Missing or empty authMethod is rejected in Claude Subscription mode."
            }
        } else if !allowedAuthMethods.contains(normalizedAuth) {
            return "Auth method '\(normalizedAuth)' is not in the allowed Claude Subscription list."
        }
        let normalizedSource = apiKeySource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !normalizedSource.isEmpty && normalizedSource != "none" {
            return "API key source '\(normalizedSource)' is rejected in Claude Subscription mode."
        }
        return nil
    }
}
