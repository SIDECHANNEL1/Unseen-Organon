import Darwin
import Foundation
import Security
import SkydiveCore

public struct OpenCodeIsolatedDirectories: Sendable, Equatable {
    public let configHome: URL
    public let dataHome: URL
    public let cacheHome: URL
    public let stateHome: URL
    public let emptyWorkdir: URL
    public let ephemeralROIDir: URL

    public init(configHome: URL, dataHome: URL, cacheHome: URL, stateHome: URL, emptyWorkdir: URL, ephemeralROIDir: URL) {
        self.configHome = configHome; self.dataHome = dataHome; self.cacheHome = cacheHome
        self.stateHome = stateHome; self.emptyWorkdir = emptyWorkdir; self.ephemeralROIDir = ephemeralROIDir
    }

    public static let `default`: OpenCodeIsolatedDirectories = {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        let root = appSupport.appendingPathComponent("Skydive", isDirectory: true)
        return OpenCodeIsolatedDirectories(
            configHome: root.appendingPathComponent("opencode-config", isDirectory: true),
            dataHome: root.appendingPathComponent("opencode-data", isDirectory: true),
            cacheHome: root.appendingPathComponent("opencode-cache", isDirectory: true),
            stateHome: root.appendingPathComponent("opencode-state", isDirectory: true),
            emptyWorkdir: root.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: caches.appendingPathComponent("app.skydive/ephemeral-roi", isDirectory: true)
        )
    }()

    public var opencodeConfigSubdir: URL { configHome.appendingPathComponent("opencode", isDirectory: true) }
    public var opencodeConfigFileURL: URL { opencodeConfigSubdir.appendingPathComponent("opencode.json", isDirectory: false) }

    public func ensureIsolatedLayoutAndWriteDenyAllConfig() throws {
        for dir in [configHome, dataHome, cacheHome, stateHome, emptyWorkdir, ephemeralROIDir] {
            guard let fd = try OpenCodeDirectoryContainment.openVerifiedDirectoryFD(at: dir, createMissing: true) else {
                throw CLISubprocessError.ioFailure("Failed to open isolated directory '\(dir.path)'.")
            }
            _ = Darwin.close(fd)
        }
        guard let configDirFD = try OpenCodeDirectoryContainment.openVerifiedDirectoryFD(at: opencodeConfigSubdir, createMissing: true) else {
            throw CLISubprocessError.ioFailure("Failed to open opencode config directory '\(opencodeConfigSubdir.path)'.")
        }
        defer { _ = Darwin.close(configDirFD) }
        try OpenCodeDirectoryContainment.atomicWriteConfigFile(
            inDirFD: configDirFD,
            fileName: "opencode.json",
            displayPath: opencodeConfigFileURL.path,
            contents: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8)
        )
    }
}

public struct OpenCodeResolvedProvider: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public init(id: String, displayName: String) { self.id = id; self.displayName = displayName }
}

public struct OpenCodeResolvedTarget: Sendable, Equatable {
    public let provider: OpenCodeResolvedProvider
    public let modelID: String
    public init(provider: OpenCodeResolvedProvider, modelID: String) {
        self.provider = provider
        self.modelID = modelID
    }
}

public enum OpenCodeTargetResolutionResult: Sendable, Equatable {
    case resolved(OpenCodeResolvedTarget)
    case authRequired
    case ambiguousOrMissingTarget(String)
}

public struct OpenCodePromptResponse: Sendable, Equatable {
    public let text: String
    public let forbiddenToolDetected: Bool
    public let inputTokens: Int?
    public init(text: String, forbiddenToolDetected: Bool, inputTokens: Int? = nil) {
        self.text = text; self.forbiddenToolDetected = forbiddenToolDetected; self.inputTokens = inputTokens
    }
}

public enum OpenCodeServerProtocol: Sendable {
    public static let denyAllConfigJSONString =
        #"{"$schema":"https://opencode.ai/config.json","permission":{"*":"deny"},"mcp":{},"plugin":[]}"#

    private static let allowedEnvBaseKeys = ["PATH", "HOME", "USER", "LANG", "TMPDIR"]
    private static let forbiddenPartTypes: Set<String> = [
        "tool", "tool-invocation", "tool_use", "tool-call", "tool_call", "tool-result", "patch", "subtask"
    ]

    public static func generateServerPassword() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func allocateEphemeralLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ProviderError.networkError("Failed to create loopback socket for port allocation.") }
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bindResult == 0 else { throw ProviderError.networkError("Failed to bind ephemeral loopback port (errno \(Darwin.errno)).") }
        var assigned = sockaddr_in(); var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &length) }
        }
        guard nameResult == 0 else { throw ProviderError.networkError("Failed to inspect assigned loopback port.") }
        return UInt16(bigEndian: assigned.sin_port)
    }

    public static func buildServeArguments(port: UInt16) -> [String] { ["serve", "--hostname", "127.0.0.1", "--port", String(port)] }

    public static func buildEnvironment(
        directories: OpenCodeIsolatedDirectories,
        password: String,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in allowedEnvBaseKeys {
            if let value = hostEnvironment[key], !value.isEmpty { env[key] = value }
        }
        if env["PATH"] == nil { env["PATH"] = "/usr/bin:/bin" }
        env["NO_COLOR"] = "1"
        env["XDG_CONFIG_HOME"] = directories.configHome.path
        env["XDG_DATA_HOME"] = directories.dataHome.path
        env["XDG_CACHE_HOME"] = directories.cacheHome.path
        env["XDG_STATE_HOME"] = directories.stateHome.path
        env["OPENCODE_SERVER_PASSWORD"] = password
        return env
    }

    public static func basicAuthorizationHeader(password: String) -> String {
        "Basic \(Data("opencode:\(password)".utf8).base64EncodedString())"
    }

    public static func splitProviderAndModel(_ rawModel: String, explicitProviderID: String?) -> (providerID: String?, modelID: String) {
        let trimmedModel = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExplicit = explicitProviderID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = trimmedModel.firstIndex(of: "/") {
            let prefix = String(trimmedModel[..<slash]).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = String(trimmedModel[trimmedModel.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = (trimmedExplicit?.isEmpty == false) ? trimmedExplicit : (prefix.isEmpty ? nil : prefix)
            return (provider, suffix)
        }
        return ((trimmedExplicit?.isEmpty == false) ? trimmedExplicit : nil, trimmedModel)
    }

    public static func makeCreateSessionRequestBody() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["permission": ["*": "deny"], "permissions": [["action": "*", "resource": "*", "effect": "deny"]]])
    }

    public static func makePromptRequestBody(systemPrompt: String, userText: String, providerID: String?, modelID: String, roiImagePNG: Data?) throws -> Data {
        let cleanProviderID = providerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanProviderID.isEmpty, !cleanModelID.isEmpty else {
            throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
        }
        var parts: [[String: Any]] = [["type": "text", "text": userText]]
        if let png = roiImagePNG, !png.isEmpty {
            parts.append(["type": "file", "mime": "image/png", "filename": "roi_current.png", "url": "data:image/png;base64,\(png.base64EncodedString())"])
        }
        let body: [String: Any] = [
            "system": systemPrompt,
            "tools": [:] as [String: Any],
            "model": ["providerID": cleanProviderID, "modelID": cleanModelID],
            "parts": parts
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    public static func parseConfigAllowsContainment(from data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let permissionKeys = ["permission", "permissions"].filter { root.keys.contains($0) }
        guard !permissionKeys.isEmpty else { return false }
        for key in permissionKeys {
            guard let raw = root[key], !(raw is NSNull), validateDenyAllPermissionNode(raw) else { return false }
        }
        guard let mcp = root["mcp"] as? [String: Any], mcp.isEmpty else { return false }
        let pluginKeys = ["plugin", "plugins"].filter { root.keys.contains($0) }
        guard !pluginKeys.isEmpty else { return false }
        for key in pluginKeys {
            guard let arr = root[key] as? [Any], arr.isEmpty else { return false }
        }
        return true
    }

    private static let forbiddenEffectValues: Set<String> = ["allow", "ask", "permit", "approve", "grant"]

    private static func validateDenyAllPermissionNode(_ value: Any) -> Bool {
        if let effect = value as? String {
            return effect.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "deny"
        }
        if let dict = value as? [String: Any] {
            guard !dict.isEmpty,
                  let wildcard = dict["*"] as? String,
                  wildcard.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "deny" else {
                return false
            }
            return validateAllNestedDeny(dict)
        }
        if let rules = value as? [Any] {
            guard !rules.isEmpty else { return false }
            var sawWildcardDeny = false
            for entry in rules {
                guard let rule = entry as? [String: Any], validateArrayPermissionRule(rule) else { return false }
                let action = (rule["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resource = (rule["resource"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if action == "*" && resource == "*" { sawWildcardDeny = true }
            }
            return sawWildcardDeny
        }
        return false
    }

    private static func validateArrayPermissionRule(_ rule: [String: Any]) -> Bool {
        guard let effect = (rule["effect"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              effect == "deny" else {
            return false
        }
        for (key, fieldValue) in rule {
            switch key {
            case "effect":
                continue
            case "action", "resource":
                guard validateRuleSelectorValue(fieldValue) else { return false }
            default:
                guard validateNestedDenyValue(fieldValue) else { return false }
            }
        }
        return true
    }

    private static func validateRuleSelectorValue(_ value: Any) -> Bool {
        if let s = value as? String {
            let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !forbiddenEffectValues.contains(lower)
        }
        if let arr = value as? [Any] {
            return !arr.isEmpty && arr.allSatisfy { validateRuleSelectorValue($0) }
        }
        if let dict = value as? [String: Any] {
            return validateNestedDenyValue(dict)
        }
        return false
    }

    private static func validateNestedDenyValue(_ value: Any) -> Bool {
        if let s = value as? String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "deny"
        }
        if let dict = value as? [String: Any] {
            guard !dict.isEmpty else { return false }
            if dict.keys.contains("effect") { return validateArrayPermissionRule(dict) }
            return dict.values.allSatisfy { validateNestedDenyValue($0) }
        }
        if let arr = value as? [Any] {
            return arr.allSatisfy { validateNestedDenyValue($0) }
        }
        return false
    }

    private static func validateAllNestedDeny(_ dict: [String: Any]) -> Bool {
        guard !dict.isEmpty else { return false }
        for (_, value) in dict {
            if let s = value as? String {
                if s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "deny" { return false }
            } else if let nested = value as? [String: Any] {
                if !validateAllNestedDeny(nested) { return false }
            } else {
                return false
            }
        }
        return true
    }

    public static func parseMCPResponseIsEmpty(from data: Data) -> Bool {
        if let array = try? JSONSerialization.jsonObject(with: data) as? [Any] { return array.isEmpty }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let array = obj["data"] as? [Any] { return array.isEmpty }
        return false
    }

    public static func parsePermissionRequestsAreEmpty(from data: Data) -> Bool { parseMCPResponseIsEmpty(from: data) }

    public static func parseSessionID(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let direct = obj["id"] as? String, !direct.isEmpty { return direct }
        if let id = (obj["data"] as? [String: Any])?["id"] as? String, !id.isEmpty { return id }
        if let id = (obj["session"] as? [String: Any])?["id"] as? String, !id.isEmpty { return id }
        return nil
    }

    public static func parseConfigDefaultTarget(from data: Data) -> (providerID: String?, modelID: String?) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawModel = obj["model"] else {
            return (nil, nil)
        }
        if let modelStr = rawModel as? String {
            let trimmed = modelStr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return (nil, nil) }
            let split = splitProviderAndModel(trimmed, explicitProviderID: nil)
            return (split.providerID, split.modelID.isEmpty ? nil : split.modelID)
        }
        if let modelObj = rawModel as? [String: Any] {
            let pid = nonEmptyString(modelObj["providerID"] as? String)
            let mid = nonEmptyString(modelObj["modelID"] as? String)
            return (pid, mid)
        }
        return (nil, nil)
    }

    public static func parseActiveProvider(from data: Data, requestedProviderID: String?) -> OpenCodeResolvedProvider? {
        let active = parseActiveProviderCandidates(from: data)
        guard !active.isEmpty else { return nil }
        let target = requestedProviderID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let target, !target.isEmpty {
            return active.first { $0.provider.id.lowercased() == target }?.provider
        }
        return active.first?.provider
    }

    public static func resolveDeterministicTarget(
        configData: Data,
        providerData: Data,
        configuredModelIdentifier: String,
        explicitProviderID: String?
    ) -> OpenCodeTargetResolutionResult {
        let active = parseActiveProviderCandidates(from: providerData)
        guard !active.isEmpty else { return .authRequired }
        let userTarget = splitProviderAndModel(configuredModelIdentifier, explicitProviderID: explicitProviderID)
        let configDefault = parseConfigDefaultTarget(from: configData)

        let matched: ActiveProviderCandidate
        if let userProvider = userTarget.providerID, !userProvider.isEmpty {
            guard let found = active.first(where: { $0.provider.id.lowercased() == userProvider.lowercased() }) else {
                return .authRequired
            }
            matched = found
        } else if let cfgProvider = configDefault.providerID, !cfgProvider.isEmpty {
            guard let found = active.first(where: { $0.provider.id.lowercased() == cfgProvider.lowercased() }) else {
                return .authRequired
            }
            matched = found
        } else if active.count == 1, let only = active.first {
            matched = only
        } else {
            return .ambiguousOrMissingTarget("Multiple active OpenCode providers without explicit selection.")
        }

        let resolvedModelID: String
        if !userTarget.modelID.isEmpty {
            resolvedModelID = userTarget.modelID
        } else if let cfgModel = configDefault.modelID, !cfgModel.isEmpty,
                  configDefault.providerID == nil || configDefault.providerID?.lowercased() == matched.provider.id.lowercased() {
            resolvedModelID = cfgModel
        } else if let provDefault = matched.defaultModelID, !provDefault.isEmpty {
            resolvedModelID = provDefault
        } else {
            return .ambiguousOrMissingTarget("OpenCode upstream model could not be deterministically resolved.")
        }
        return .resolved(OpenCodeResolvedTarget(provider: matched.provider, modelID: resolvedModelID))
    }

    private struct ActiveProviderCandidate {
        let provider: OpenCodeResolvedProvider
        let defaultModelID: String?
    }

    private static func parseActiveProviderCandidates(from data: Data) -> [ActiveProviderCandidate] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let connectedIDs = Set((obj["connected"] as? [String])?.map { $0.lowercased() } ?? [])
        let topDefaults = (obj["default"] as? [String: String]) ?? [:]
        let entries = (obj["data"] as? [[String: Any]]) ?? (obj["providers"] as? [[String: Any]]) ?? (obj["all"] as? [[String: Any]]) ?? []
        var active: [ActiveProviderCandidate] = []
        for entry in entries {
            guard let id = nonEmptyString(entry["id"] as? String) else { continue }
            let status = (entry["status"] as? String)?.lowercased()
            let isActive = (entry["authenticated"] as? Bool) == true || (entry["connected"] as? Bool) == true
                || (entry["active"] as? Bool) == true || (entry["configured"] as? Bool) == true
                || status == "connected" || status == "authenticated" || status == "active" || connectedIDs.contains(id.lowercased())
            guard isActive else { continue }
            let name = nonEmptyString(entry["name"] as? String) ?? id
            let defaultModel = nonEmptyString(topDefaults[id])
                ?? nonEmptyString(entry["defaultModel"] as? String)
                ?? nonEmptyString(entry["default_model"] as? String)
                ?? nonEmptyString(entry["model"] as? String)
                ?? extractSingleModelID(from: entry["models"])
            active.append(ActiveProviderCandidate(provider: OpenCodeResolvedProvider(id: id, displayName: name), defaultModelID: defaultModel))
        }
        return active
    }

    private static func extractSingleModelID(from raw: Any?) -> String? {
        if let dict = raw as? [String: Any], dict.count == 1, let key = dict.keys.first { return nonEmptyString(key) }
        if let arr = raw as? [[String: Any]], arr.count == 1, let id = arr.first?["id"] as? String { return nonEmptyString(id) }
        if let arr = raw as? [String], arr.count == 1 { return nonEmptyString(arr.first) }
        return nil
    }

    private static func nonEmptyString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    public static func parsePromptResponse(data: Data, contentType: String?) -> OpenCodePromptResponse {
        if (contentType?.lowercased() ?? "").contains("text/event-stream"), let raw = String(data: data, encoding: .utf8) {
            return parsePromptSSE(raw)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return OpenCodePromptResponse(text: String(data: data, encoding: .utf8) ?? "", forbiddenToolDetected: false, inputTokens: nil)
        }
        return inspectPromptJSONObject(obj)
    }

    private static func parsePromptSSE(_ raw: String) -> OpenCodePromptResponse {
        var collectedText = ""; var forbidden = false; var tokens: Int?
        var eventDataLines: [String] = []
        func consumeJSONPayload(_ payload: String) -> Bool {
            guard !payload.isEmpty, payload != "[DONE]", let d = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
            let parsed = inspectPromptJSONObject(obj)
            if parsed.forbiddenToolDetected { forbidden = true }
            if !parsed.text.isEmpty { collectedText.append(parsed.text) }
            if let t = parsed.inputTokens, t > (tokens ?? 0) { tokens = t }
            return true
        }
        func flushEvent() {
            guard !eventDataLines.isEmpty else { return }
            let lines = eventDataLines
            eventDataLines.removeAll(keepingCapacity: true)
            let joined = lines.joined(separator: "\n")
            if joined.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" { return }
            if consumeJSONPayload(joined) { return }
            if lines.count > 1 {
                for line in lines { _ = consumeJSONPayload(line.trimmingCharacters(in: .whitespaces)) }
            }
        }
        var normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.hasPrefix("\u{FEFF}") { normalized.removeFirst() }
        for line in normalized.components(separatedBy: "\n") {
            if line.isEmpty { flushEvent(); continue }
            guard line.hasPrefix("data:") else { continue }
            let afterPrefix = line.dropFirst(5)
            eventDataLines.append(afterPrefix.hasPrefix(" ") ? String(afterPrefix.dropFirst()) : String(afterPrefix))
        }
        flushEvent()
        return OpenCodePromptResponse(text: collectedText, forbiddenToolDetected: forbidden, inputTokens: tokens)
    }

    private static func inspectPromptJSONObject(_ obj: [String: Any]) -> OpenCodePromptResponse {
        let root = (obj["data"] as? [String: Any]) ?? obj
        var forbidden = containsForbiddenToolFields(in: obj); var textParts: [String] = []
        for part in (root["parts"] as? [[String: Any]]) ?? [] {
            let type = (part["type"] as? String)?.lowercased() ?? ""
            if forbiddenPartTypes.contains(type) { forbidden = true }
            if (type == "text" || type.isEmpty), let text = part["text"] as? String, !text.isEmpty { textParts.append(text) }
        }
        if let delta = root["delta"] as? String, !delta.isEmpty { textParts.append(delta) }
        if textParts.isEmpty, let direct = root["text"] as? String, !direct.isEmpty { textParts.append(direct) }
        let usage = (root["usage"] as? [String: Any]) ?? ((root["info"] as? [String: Any])?["tokens"] as? [String: Any])
        return OpenCodePromptResponse(text: textParts.joined(), forbiddenToolDetected: forbidden, inputTokens: (usage?["input_tokens"] as? Int) ?? (usage?["input"] as? Int))
    }

    private static func containsForbiddenToolFields(in value: Any, depth: Int = 0) -> Bool {
        if depth > 16 { return true }
        if let dict = value as? [String: Any] {
            if let type = (dict["type"] as? String)?.lowercased(), forbiddenPartTypes.contains(type) { return true }
            for key in ["toolCalls", "tool_calls", "toolInvocations", "tool_invocations", "toolUses", "tool_uses"] {
                if let arr = dict[key] as? [Any], !arr.isEmpty { return true }
            }
            for key in ["toolName", "tool_name"] {
                if let name = dict[key] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            }
            for key in ["tool", "toolUse", "tool_use", "functionCall", "function_call"] {
                if let raw = dict[key], !(raw is NSNull) { return true }
            }
            return dict.values.contains { containsForbiddenToolFields(in: $0, depth: depth + 1) }
        }
        if let arr = value as? [Any] {
            return arr.contains { containsForbiddenToolFields(in: $0, depth: depth + 1) }
        }
        return false
    }
}
