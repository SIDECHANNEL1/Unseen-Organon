import CoreFoundation
import Foundation
import SkydiveCore

public enum CodexRPCIncomingMessage {
    case response(id: Int, result: [String: Any]?, error: [String: Any]?)
    case serverRequest(id: AnyHashableString, method: String, params: [String: Any])
    case notification(method: String, params: [String: Any])
    case malformed(String)
}

public struct AnyHashableString: Sendable, Equatable, Hashable {
    public let rawJSONValue: String
    public let intValue: Int?
    public let stringValue: String?

    public init(rawJSONValue: String, intValue: Int? = nil, stringValue: String? = nil) {
        self.rawJSONValue = rawJSONValue
        self.intValue = intValue
        self.stringValue = stringValue
    }

    public var jsonObject: Any {
        if let intValue { return intValue }
        if let stringValue { return stringValue }
        if rawJSONValue == "null" { return NSNull() }
        return rawJSONValue
    }
}

public struct CodexAccountReadOutcome: Sendable, Equatable {
    public let isSignedIn: Bool
    public let accountSummary: String?
    public let unsupportedAccountType: String?
    public let invalidResponseReason: String?

    public init(
        isSignedIn: Bool,
        accountSummary: String?,
        unsupportedAccountType: String? = nil,
        invalidResponseReason: String? = nil
    ) {
        self.isSignedIn = isSignedIn
        self.accountSummary = accountSummary
        self.unsupportedAccountType = unsupportedAccountType
        self.invalidResponseReason = invalidResponseReason
    }
}

public struct CodexLoginStartOutcome: Sendable, Equatable {
    public let loginID: String?
    public let verificationURL: String?
    public let userCode: String?
    public let instructions: String?
}

public struct CodexLoginCompletedOutcome: Sendable, Equatable {
    public let loginID: String?
    public let success: Bool
    public let errorMessage: String?
}

public struct CodexTurnCompletedOutcome: Sendable, Equatable {
    public let threadID: String?
    public let turnID: String?
    public let status: String
    public let errorCode: String?
    public let errorMessage: String?
}

public enum CodexAppServerProtocol: Sendable {
    public static let disabledFeatureFlags: [String] = [
        "shell_tool",
        "unified_exec",
        "unified_exec_tty",
        "sleep_tool",
        "apps",
        "plugins",
        "multi_agent",
        "computer_use",
        "browser_use",
        "browser_use_external",
        "browser_use_full_cdp_access",
        "in_app_browser",
        "in_app_local_automation",
        "hooks",
        "write_stdin_approval",
        "view_image"
    ]

    public static let allowedThreadItemTypes: Set<String> = [
        "userMessage",
        "agentMessage",
        "reasoning",
        "plan",
        "contextCompaction"
    ]

    private static let forbiddenNotificationPrefixes: [String] = [
        "mcpServer/",
        "item/autoApprovalReview/",
        "item/commandExecution/",
        "item/fileChange/",
        "item/dynamicToolCall/",
        "item/tool/",
        "item/mcpToolCall/",
        "item/webSearch/",
        "item/viewImage/",
        "command/exec/",
        "hook/"
    ]

    public static func buildServerArguments() -> [String] {
        var args = [
            "app-server",
            "--listen", "stdio://",
            "--strict-config",
            "-c", "mcp_servers={}",
            "-c", "approval_policy=\"never\"",
            "-c", "sandbox_mode=\"read-only\"",
            "-c", "web_search=\"disabled\""
        ]
        for flag in disabledFeatureFlags {
            args.append("--disable")
            args.append(flag)
        }
        return args
    }

    public static func encodeRequest(id: Int, method: String, params: [String: Any]? = nil) throws -> String {
        var obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let params {
            obj["params"] = params
        }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let line = String(data: data, encoding: .utf8) else {
            throw ProviderError.networkError("Failed to encode Codex JSON-RPC request.")
        }
        return line
    }

    public static func encodeNotification(method: String, params: [String: Any] = [:]) throws -> String {
        let obj: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let line = String(data: data, encoding: .utf8) else {
            throw ProviderError.networkError("Failed to encode Codex JSON-RPC notification.")
        }
        return line
    }

    public static func makeInitializeRequest(id: Int) throws -> String {
        try encodeRequest(
            id: id,
            method: "initialize",
            params: [
                "clientInfo": ["name": "skydive", "title": "Skydive", "version": "0.1.0"]
            ]
        )
    }

    public static func makeMCPServerStatusListRequest(id: Int) throws -> String {
        try encodeRequest(id: id, method: "mcpServerStatus/list", params: [:])
    }

    public static func makeConfigReadRequest(id: Int) throws -> String {
        try encodeRequest(id: id, method: "config/read", params: [:])
    }

    public static func makeAccountLogoutRequest(id: Int) throws -> String {
        try encodeRequest(id: id, method: "account/logout", params: nil)
    }

    public static func makeThreadStartRequest(
        id: Int,
        model: String,
        emptyWorkdirPath: String,
        baseInstructions: String
    ) throws -> String {
        try encodeRequest(
            id: id,
            method: "thread/start",
            params: [
                "ephemeral": true,
                "approvalPolicy": "never",
                "sandbox": "read-only",
                "cwd": emptyWorkdirPath,
                "baseInstructions": baseInstructions,
                "model": model
            ]
        )
    }

    public static func makeTurnStartRequest(
        id: Int,
        threadID: String,
        text: String,
        localImagePath: String?,
        outputSchema: [String: Any]
    ) throws -> String {
        var inputItems: [[String: Any]] = [["type": "text", "text": text]]
        if let localImagePath {
            inputItems.append(["type": "localImage", "path": localImagePath])
        }
        return try encodeRequest(
            id: id,
            method: "turn/start",
            params: [
                "threadId": threadID,
                "input": inputItems,
                "outputSchema": outputSchema
            ]
        )
    }

    public static func makeTurnInterruptRequest(id: Int, threadID: String, turnID: String) throws -> String {
        try encodeRequest(id: id, method: "turn/interrupt", params: ["threadId": threadID, "turnId": turnID])
    }

    public static func parseIncomingLine(_ line: String) -> CodexRPCIncomingMessage {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .malformed(trimmed)
        }
        let method = root["method"] as? String
        let hasIDKey = root.keys.contains("id")
        let rawID = root["id"]
        if let method, hasIDKey {
            let parsedID: AnyHashableString
            if rawID == nil || rawID is NSNull {
                parsedID = AnyHashableString(rawJSONValue: "null")
            } else if let rawID, !isStrictJSONBoolean(rawID), let intID = rawID as? Int {
                parsedID = AnyHashableString(rawJSONValue: String(intID), intValue: intID)
            } else if let strID = rawID as? String {
                parsedID = AnyHashableString(rawJSONValue: strID, stringValue: strID)
            } else if let rawID {
                parsedID = AnyHashableString(rawJSONValue: String(describing: rawID))
            } else {
                parsedID = AnyHashableString(rawJSONValue: "null")
            }
            return .serverRequest(id: parsedID, method: method, params: (root["params"] as? [String: Any]) ?? [:])
        }
        if let method {
            return .notification(method: method, params: (root["params"] as? [String: Any]) ?? [:])
        }
        if let rawID, !(rawID is NSNull), !isStrictJSONBoolean(rawID) {
            if let intID = rawID as? Int {
                return .response(id: intID, result: root["result"] as? [String: Any], error: root["error"] as? [String: Any])
            }
            if let numID = rawID as? NSNumber {
                return .response(id: numID.intValue, result: root["result"] as? [String: Any], error: root["error"] as? [String: Any])
            }
            if let strID = rawID as? String, let intID = Int(strID) {
                return .response(id: intID, result: root["result"] as? [String: Any], error: root["error"] as? [String: Any])
            }
        }
        return .malformed(trimmed)
    }

    private static func isStrictJSONBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// Shared containment guard enforced by both `CodexAppServerBackend` and `CLIRuntimeAuthController`.
    /// Rejects ALL server-initiated requests and every forbidden tool/MCP/review/media notification.
    public static func forbiddenToolReason(for message: CodexRPCIncomingMessage) -> String? {
        switch message {
        case .serverRequest(_, let method, _):
            return "Server initiated unsupported request '\(method)'."
        case .notification(let method, let params):
            if forbiddenNotificationPrefixes.contains(where: { method.hasPrefix($0) }) {
                return "Runtime emitted forbidden tool notification '\(method)'."
            }
            if method == "item/started" || method == "item/completed" {
                guard let item = params["item"] as? [String: Any],
                      let itemType = item["type"] as? String else {
                    return "Runtime emitted thread item notification missing valid item type."
                }
                if !allowedThreadItemTypes.contains(itemType) {
                    return "Runtime emitted forbidden thread item type '\(itemType)'."
                }
            }
            return nil
        case .response, .malformed:
            return nil
        }
    }

    public static func isModelRerouted(_ message: CodexRPCIncomingMessage) -> Bool {
        if case .notification(let method, _) = message, method == "model/rerouted" {
            return true
        }
        return false
    }

    public static func validateMCPServerStatusResult(_ result: [String: Any]?) -> String? {
        guard let result else {
            return "mcpServerStatus/list returned empty result."
        }
        guard let data = result["data"] as? [Any] else {
            return "mcpServerStatus/list result is missing 'data' array."
        }
        guard data.isEmpty else {
            return "mcpServerStatus/list reported \(data.count) active MCP server(s); expected 0."
        }
        if let cursor = result["nextCursor"], !(cursor is NSNull) {
            return "mcpServerStatus/list returned non-null nextCursor."
        }
        return nil
    }

    public static func validateConfigReadResult(_ result: [String: Any]?) -> String? {
        guard let result else {
            return "config/read returned empty result."
        }
        let cfg: [String: Any]
        if let nested = result["config"] {
            guard let nestedDict = nested as? [String: Any] else {
                return "config/read 'config' field is not a dictionary."
            }
            cfg = nestedDict
        } else {
            cfg = result
        }
        guard (cfg["approval_policy"] as? String) == "never" else {
            return "config/read approval_policy is not 'never'."
        }
        guard (cfg["sandbox_mode"] as? String) == "read-only" else {
            return "config/read sandbox_mode is not 'read-only'."
        }
        guard (cfg["web_search"] as? String) == "disabled" else {
            return "config/read web_search is not 'disabled'."
        }
        if let rawMCP = cfg["mcp_servers"], !(rawMCP is NSNull) {
            guard let mcpDict = rawMCP as? [String: Any], mcpDict.isEmpty else {
                return "config/read mcp_servers is not empty."
            }
        }
        guard let features = cfg["features"] as? [String: Any] else {
            return "config/read 'features' field is missing or not a dictionary."
        }
        for flag in disabledFeatureFlags {
            guard let rawValue = features[flag] else {
                return "config/read features is missing required disabled flag '\(flag)'."
            }
            guard isStrictJSONBoolean(rawValue), (rawValue as? Bool) == false else {
                return "config/read forbidden feature '\(flag)' is enabled or non-boolean."
            }
        }
        return nil
    }

    public static func parseAccountReadResult(_ result: [String: Any]?) -> CodexAccountReadOutcome {
        guard let result else {
            return CodexAccountReadOutcome(
                isSignedIn: false,
                accountSummary: nil,
                invalidResponseReason: "Codex CLI account/read returned missing result object."
            )
        }
        guard result.keys.contains("account"), let rawAccount = result["account"] else {
            return CodexAccountReadOutcome(
                isSignedIn: false,
                accountSummary: nil,
                invalidResponseReason: "Codex CLI account/read result is missing 'account' key."
            )
        }
        if rawAccount is NSNull {
            return CodexAccountReadOutcome(isSignedIn: false, accountSummary: nil)
        }
        guard let account = rawAccount as? [String: Any] else {
            return CodexAccountReadOutcome(
                isSignedIn: false,
                accountSummary: nil,
                invalidResponseReason: "Codex CLI account/read 'account' field has invalid type."
            )
        }
        guard let type = (account["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !type.isEmpty else {
            return CodexAccountReadOutcome(
                isSignedIn: false,
                accountSummary: nil,
                unsupportedAccountType: "missing"
            )
        }
        guard type == "chatgpt" else {
            return CodexAccountReadOutcome(
                isSignedIn: false,
                accountSummary: nil,
                unsupportedAccountType: type
            )
        }
        let email = (account["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let plan = (account["planType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = [email, plan.map { "(\($0))" }].compactMap { $0 }.filter { !$0.isEmpty }
        let summary = parts.isEmpty ? "ChatGPT Subscription" : parts.joined(separator: " ")
        return CodexAccountReadOutcome(isSignedIn: true, accountSummary: summary, unsupportedAccountType: nil)
    }

    public static func parseLoginStartResult(_ result: [String: Any]?) -> CodexLoginStartOutcome {
        guard let result else {
            return CodexLoginStartOutcome(loginID: nil, verificationURL: nil, userCode: nil, instructions: nil)
        }
        let rawLoginID = result["loginId"] as? String
        let loginID = (rawLoginID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? rawLoginID : nil
        let authURL = (result["authUrl"] as? String) ?? (result["verificationUrl"] as? String)
        let userCode = result["userCode"] as? String
        let instructions: String?
        if let userCode, !userCode.isEmpty {
            instructions = "Open the official ChatGPT verification URL and enter the one-time code."
        } else if authURL != nil {
            instructions = "Complete ChatGPT sign-in in your browser using the official URL."
        } else {
            instructions = nil
        }
        return CodexLoginStartOutcome(loginID: loginID, verificationURL: authURL, userCode: userCode, instructions: instructions)
    }

    public static func parseCancelLoginStatus(from result: [String: Any]?) -> String? {
        (result?["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseLoginCompletedNotification(_ params: [String: Any]) -> CodexLoginCompletedOutcome {
        let loginID = params["loginId"] as? String
        let success = (params["success"] as? Bool) ?? false
        let errorMessage = params["error"] as? String
        return CodexLoginCompletedOutcome(loginID: loginID, success: success, errorMessage: errorMessage)
    }

    public static func parseThreadID(from result: [String: Any]?) -> String? {
        guard let thread = result?["thread"] as? [String: Any] else { return nil }
        let id = (thread["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (id?.isEmpty == false) ? id : nil
    }

    public static func parseTurnID(from result: [String: Any]?) -> String? {
        guard let turn = result?["turn"] as? [String: Any] else { return nil }
        let id = (turn["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (id?.isEmpty == false) ? id : nil
    }

    public static func parseCompletedAgentMessageText(from params: [String: Any]) -> String? {
        guard let item = params["item"] as? [String: Any],
              (item["type"] as? String) == "agentMessage",
              let text = item["text"] as? String,
              !text.isEmpty else {
            return nil
        }
        return text
    }

    public static func parseTurnCompleted(from params: [String: Any]) -> CodexTurnCompletedOutcome {
        let turn = params["turn"] as? [String: Any]
        let error = turn?["error"] as? [String: Any]
        return CodexTurnCompletedOutcome(
            threadID: params["threadId"] as? String,
            turnID: turn?["id"] as? String,
            status: (turn?["status"] as? String) ?? "unknown",
            errorCode: extractCodexErrorCode(from: error),
            errorMessage: error?["message"] as? String
        )
    }

    public static func extractCodexErrorCode(from errorObj: [String: Any]?) -> String? {
        guard let errorObj else { return nil }
        if let info = errorObj["codexErrorInfo"] as? String { return info }
        if let infoDict = errorObj["codexErrorInfo"] as? [String: Any] {
            if let key = infoDict.keys.first { return key }
        }
        if let code = errorObj["code"] as? String { return code }
        if let intCode = errorObj["code"] as? Int { return String(intCode) }
        return nil
    }

    public static func mapErrorToProviderError(code: String?, message: String?) -> ProviderError {
        let combined = "\(code ?? "") \(message ?? "")".lowercased()
        if combined.contains("ratelimitexceeded")
            || combined.contains("usagelimitexceeded")
            || combined.contains("sessionbudgetexceeded")
            || combined.contains("rate_limit")
            || combined.contains("rate limit")
            || combined.contains("usage limit")
            || combined.contains("quota")
            || combined.contains("429")
            || combined.contains("overloaded") {
            return .quotaOrRateLimited(retryAfterSeconds: nil)
        }
        if combined.contains("unauthorized")
            || combined.contains("unauthenticated")
            || combined.contains("not logged in")
            || combined.contains("auth required")
            || combined.contains("401")
            || combined.contains("login required") {
            return .authRequired
        }
        let detail = (message?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? message!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "Codex app-server error."
        return .networkError(detail)
    }
}
