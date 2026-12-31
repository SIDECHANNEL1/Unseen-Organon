import Foundation

public struct CanonicalOrigin: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
    public var scheme: String
    public var host: String
    public var port: Int

    public init(scheme: String, host: String, port: Int) {
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port
    }

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        self.init(components: components)
    }

    public init?(urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
            return nil
        }
        self.init(components: components)
    }

    private init?(components: URLComponents) {
        guard let rawScheme = components.scheme?.lowercased(), !rawScheme.isEmpty,
              let rawHost = components.host?.lowercased(), !rawHost.isEmpty else {
            return nil
        }

        let resolvedPort: Int
        if let explicitPort = components.port {
            guard explicitPort > 0 && explicitPort <= 65_535 else {
                return nil
            }
            resolvedPort = explicitPort
        } else {
            switch rawScheme {
            case "http":
                resolvedPort = 80
            case "https":
                resolvedPort = 443
            default:
                return nil
            }
        }

        self.scheme = rawScheme
        self.host = rawHost
        self.port = resolvedPort
    }

    public var originString: String {
        "\(scheme)://\(host):\(port)"
    }

    public var description: String {
        originString
    }
}

public enum ModelSpeedTier: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case standard
    case fastest

    public var displayName: String { self == .standard ? "Standard" : "Fastest" }
}

public enum EndpointPreset: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case appleFoundationModels
    case lmStudio
    case ollama
    case mlxLM
    case openAICompatibleCustom
    case codexCLI
    case claudeCodeCLI
    case anthropicAPI
    case geminiAPI
    case geminiVertexADC
    case openCodeCLI

    public var displayName: String {
        switch self {
        case .appleFoundationModels:
            return "Apple Foundation Models (On-Device)"
        case .lmStudio:
            return "LM Studio (127.0.0.1:1234/v1)"
        case .ollama:
            return "Ollama (127.0.0.1:11434/v1)"
        case .mlxLM:
            return "MLX LM (127.0.0.1:8080)"
        case .openAICompatibleCustom:
            return "Custom OpenAI-Compatible URL"
        case .codexCLI:
            return "Codex CLI (ChatGPT Subscription)"
        case .claudeCodeCLI:
            return "Claude Code CLI (Claude Subscription)"
        case .anthropicAPI:
            return "Anthropic Messages API"
        case .geminiAPI:
            return "Gemini API (API Key)"
        case .geminiVertexADC:
            return "Gemini / Vertex AI (ADC)"
        case .openCodeCLI:
            return "OpenCode (Isolated Local Server)"
        }
    }

    public var defaultBaseURLString: String? {
        switch self {
        case .appleFoundationModels, .codexCLI, .claudeCodeCLI, .openCodeCLI, .geminiVertexADC:
            return nil
        case .lmStudio:
            return "http://127.0.0.1:1234/v1"
        case .ollama:
            return "http://127.0.0.1:11434/v1"
        case .mlxLM:
            return "http://127.0.0.1:8080"
        case .openAICompatibleCustom:
            return ""
        case .anthropicAPI:
            return "https://api.anthropic.com"
        case .geminiAPI:
            return "https://generativelanguage.googleapis.com"
        }
    }

    public var defaultAcceptsStillImages: Bool {
        switch self {
        case .mlxLM:
            return false
        case .appleFoundationModels, .lmStudio, .ollama, .openAICompatibleCustom,
             .codexCLI, .claudeCodeCLI, .anthropicAPI, .geminiAPI, .geminiVertexADC, .openCodeCLI:
            return true
        }
    }

    public var isCLIRuntimePreset: Bool {
        switch self {
        case .codexCLI, .claudeCodeCLI:
            return true
        case .appleFoundationModels, .lmStudio, .ollama, .mlxLM, .openAICompatibleCustom,
             .anthropicAPI, .geminiAPI, .geminiVertexADC, .openCodeCLI:
            return false
        }
    }

    public var requiresEmptyBaseURL: Bool {
        switch self {
        case .codexCLI, .claudeCodeCLI, .openCodeCLI:
            return true
        case .appleFoundationModels, .lmStudio, .ollama, .mlxLM, .openAICompatibleCustom,
             .anthropicAPI, .geminiAPI, .geminiVertexADC:
            return false
        }
    }

    public var allowsEmptyBaseURL: Bool {
        switch self {
        case .appleFoundationModels, .codexCLI, .claudeCodeCLI, .openCodeCLI, .geminiVertexADC:
            return true
        case .lmStudio, .ollama, .mlxLM, .openAICompatibleCustom, .anthropicAPI, .geminiAPI:
            return false
        }
    }

    public var usesStoredAPIKey: Bool {
        switch self {
        case .appleFoundationModels, .codexCLI, .claudeCodeCLI, .openCodeCLI, .geminiVertexADC:
            return false
        case .lmStudio, .ollama, .mlxLM, .openAICompatibleCustom, .anthropicAPI, .geminiAPI:
            return true
        }
    }

    public var supportsModelSpeedTier: Bool {
        switch self {
        case .anthropicAPI, .geminiAPI, .geminiVertexADC:
            return true
        case .appleFoundationModels, .lmStudio, .ollama, .mlxLM, .openAICompatibleCustom,
             .codexCLI, .claudeCodeCLI, .openCodeCLI:
            return false
        }
    }

    public var requiresHTTPS: Bool {
        switch self {
        case .anthropicAPI, .geminiAPI, .geminiVertexADC:
            return true
        case .appleFoundationModels, .lmStudio, .ollama, .mlxLM, .openAICompatibleCustom,
             .codexCLI, .claudeCodeCLI, .openCodeCLI:
            return false
        }
    }

    public var defaultModelIdentifier: String? {
        switch self {
        case .codexCLI:
            return "gpt-5.4"
        case .claudeCodeCLI:
            return "sonnet"
        case .anthropicAPI:
            return "claude-sonnet-4-6"
        case .geminiAPI, .geminiVertexADC:
            return "gemini-2.5-flash"
        case .appleFoundationModels, .lmStudio, .ollama, .mlxLM, .openAICompatibleCustom, .openCodeCLI:
            return nil
        }
    }
}

public enum OpenAIAPIStyle: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case responses
    case chatCompletions
}

public enum OllamaLocalityStatus: Sendable, Equatable, Hashable, Codable {
    case verifiedLocal(digest: String)
    case externalOllamaCloud(reason: String)
    case externalUnverifiedRoute(reason: String)

    public var isVerifiedLocal: Bool {
        if case .verifiedLocal = self {
            return true
        }
        return false
    }

    public var badgeLabel: String {
        switch self {
        case .verifiedLocal:
            return "Local Weights Verified"
        case .externalOllamaCloud:
            return "External: Ollama Cloud"
        case .externalUnverifiedRoute:
            return "External: Unverified Ollama Route"
        }
    }
}

public struct EndpointConfiguration: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var displayName: String
    public var preset: EndpointPreset
    public var baseURLString: String
    public var apiStyle: OpenAIAPIStyle
    public var modelIdentifier: String
    public var visionOverride: Bool?
    public var structuredJSONOverride: Bool?
    public var externalRouteAcknowledged: Bool
    public var modelSpeedTier: ModelSpeedTier
    public var vertexProjectID: String?
    public var vertexLocation: String?
    public var openCodeProviderID: String?

    private enum CodingKeys: String, CodingKey {
        case id, displayName, preset, baseURLString, apiStyle, modelIdentifier
        case visionOverride, structuredJSONOverride, externalRouteAcknowledged
        case modelSpeedTier, vertexProjectID, vertexLocation, openCodeProviderID
    }

    public init(
        id: UUID = UUID(),
        displayName: String? = nil,
        preset: EndpointPreset,
        baseURLString: String,
        apiStyle: OpenAIAPIStyle = .chatCompletions,
        modelIdentifier: String,
        visionOverride: Bool? = nil,
        structuredJSONOverride: Bool? = nil,
        externalRouteAcknowledged: Bool = false,
        modelSpeedTier: ModelSpeedTier = .standard,
        vertexProjectID: String? = nil,
        vertexLocation: String? = nil,
        openCodeProviderID: String? = nil
    ) {
        self.id = id
        self.displayName = displayName ?? preset.displayName
        self.preset = preset
        self.baseURLString = baseURLString
        self.apiStyle = apiStyle
        self.modelIdentifier = modelIdentifier
        self.visionOverride = visionOverride
        self.structuredJSONOverride = structuredJSONOverride
        self.externalRouteAcknowledged = externalRouteAcknowledged
        self.modelSpeedTier = modelSpeedTier
        self.vertexProjectID = vertexProjectID
        self.vertexLocation = vertexLocation
        self.openCodeProviderID = openCodeProviderID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        preset = try c.decode(EndpointPreset.self, forKey: .preset)
        baseURLString = try c.decode(String.self, forKey: .baseURLString)
        apiStyle = try c.decode(OpenAIAPIStyle.self, forKey: .apiStyle)
        modelIdentifier = try c.decode(String.self, forKey: .modelIdentifier)
        visionOverride = try c.decodeIfPresent(Bool.self, forKey: .visionOverride)
        structuredJSONOverride = try c.decodeIfPresent(Bool.self, forKey: .structuredJSONOverride)
        externalRouteAcknowledged = try c.decode(Bool.self, forKey: .externalRouteAcknowledged)
        modelSpeedTier = try c.decodeIfPresent(ModelSpeedTier.self, forKey: .modelSpeedTier) ?? .standard
        vertexProjectID = try c.decodeIfPresent(String.self, forKey: .vertexProjectID)
        vertexLocation = try c.decodeIfPresent(String.self, forKey: .vertexLocation)
        openCodeProviderID = try c.decodeIfPresent(String.self, forKey: .openCodeProviderID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(preset, forKey: .preset)
        try c.encode(baseURLString, forKey: .baseURLString)
        try c.encode(apiStyle, forKey: .apiStyle)
        try c.encode(modelIdentifier, forKey: .modelIdentifier)
        try c.encodeIfPresent(visionOverride, forKey: .visionOverride)
        try c.encodeIfPresent(structuredJSONOverride, forKey: .structuredJSONOverride)
        try c.encode(externalRouteAcknowledged, forKey: .externalRouteAcknowledged)
        try c.encode(modelSpeedTier, forKey: .modelSpeedTier)
        try c.encodeIfPresent(vertexProjectID, forKey: .vertexProjectID)
        try c.encodeIfPresent(vertexLocation, forKey: .vertexLocation)
        try c.encodeIfPresent(openCodeProviderID, forKey: .openCodeProviderID)
    }

    public var canonicalOrigin: CanonicalOrigin? {
        CanonicalOrigin(urlString: baseURLString)
    }

    public var effectiveAcceptsStillImages: Bool {
        visionOverride ?? preset.defaultAcceptsStillImages
    }
}

public enum SavedModelSelection: Sendable, Equatable, Hashable, Codable {
    case appleFoundationModels
    case configuredEndpoint(endpointID: UUID)
}

public struct VertexADCStatusSummary: Sendable, Equatable, Hashable, Codable {
    public var projectID: String
    public var location: String
    public var credentialType: String
    public var principalHint: String?
    public var resolvedScopes: [String]
    public var billingProjectNotice: String
    public var credentialSourceLabel: String

    public init(projectID: String, location: String, credentialType: String, principalHint: String? = nil, resolvedScopes: [String] = [], billingProjectNotice: String, credentialSourceLabel: String) {
        self.projectID = projectID; self.location = location; self.credentialType = credentialType
        self.principalHint = principalHint; self.resolvedScopes = resolvedScopes
        self.billingProjectNotice = billingProjectNotice; self.credentialSourceLabel = credentialSourceLabel
    }
}

public struct ConnectionProbeResult: Sendable, Equatable, Codable {
    public var endpointID: UUID
    public var checkedAt: Date
    public var reachable: Bool
    public var httpStatusCode: Int?
    public var detectedAcceptsStillImages: Bool?
    public var detectedStructuredOutput: StructuredOutputMode?
    public var ollamaLocality: OllamaLocalityStatus?
    public var latencyMs: Int?
    public var errorDescription: String?
    public var resolvedProvenanceBadge: ProvenanceBadge?
    public var vertexADCDisclosure: VertexADCStatusSummary?

    public init(
        endpointID: UUID,
        checkedAt: Date = Date(),
        reachable: Bool,
        httpStatusCode: Int? = nil,
        detectedAcceptsStillImages: Bool? = nil,
        detectedStructuredOutput: StructuredOutputMode? = nil,
        ollamaLocality: OllamaLocalityStatus? = nil,
        latencyMs: Int? = nil,
        errorDescription: String? = nil,
        resolvedProvenanceBadge: ProvenanceBadge? = nil,
        vertexADCDisclosure: VertexADCStatusSummary? = nil
    ) {
        self.endpointID = endpointID
        self.checkedAt = checkedAt
        self.reachable = reachable
        self.httpStatusCode = httpStatusCode
        self.detectedAcceptsStillImages = detectedAcceptsStillImages
        self.detectedStructuredOutput = detectedStructuredOutput
        self.ollamaLocality = ollamaLocality
        self.latencyMs = latencyMs
        self.errorDescription = errorDescription
        self.resolvedProvenanceBadge = resolvedProvenanceBadge
        self.vertexADCDisclosure = vertexADCDisclosure
    }
}

public enum KeychainPersistenceMode: Sendable, Equatable, Hashable, Codable {
    case systemDataProtectionKeychain
    case sessionEphemeralFallback(reason: String) // Active under ad-hoc signing when SecItem returns -34018
}
