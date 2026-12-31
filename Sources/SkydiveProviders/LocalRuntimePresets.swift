import Foundation
import SkydiveCore

/// Passive metadata and default configuration factory for local inference server presets
/// (`DESIGN.md` §3.2 #2, §3.5.3, §3.6, §6.4; `M1_DECISIONS.md` #4).
///
/// Local presets are strictly passive catalogue definitions: they are never auto-selected on first launch
/// and never promoted or substituted when `AppleFMBackend` reports `unavailable(.modelNotReady)`.
public struct LocalRuntimePresetDescriptor: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: EndpointPreset { preset }

    public let preset: EndpointPreset
    public let displayName: String
    public let shortName: String
    public let defaultBaseURLString: String
    public let canonicalOrigin: CanonicalOrigin
    public let defaultAPIStyle: OpenAIAPIStyle
    public let supportedAPIStyles: [OpenAIAPIStyle]
    public let acceptsStillImagesByDefault: Bool
    public let supportsOptionalLocalAPIToken: Bool
    public let ignoresDummyAPIKeyLocally: Bool
    public let requiresAPIKey: Bool
    public let requiresOllamaLocalityClassification: Bool
    public let isAutoSelectedOnFirstLaunch: Bool
    public let isPromotedAsAppleFMFallback: Bool
    public let inlineAdvisoryNotice: String?

    public init(
        preset: EndpointPreset,
        displayName: String,
        shortName: String,
        defaultBaseURLString: String,
        canonicalOrigin: CanonicalOrigin,
        defaultAPIStyle: OpenAIAPIStyle,
        supportedAPIStyles: [OpenAIAPIStyle],
        acceptsStillImagesByDefault: Bool,
        supportsOptionalLocalAPIToken: Bool,
        ignoresDummyAPIKeyLocally: Bool,
        requiresAPIKey: Bool,
        requiresOllamaLocalityClassification: Bool,
        inlineAdvisoryNotice: String?
    ) {
        self.preset = preset
        self.displayName = displayName
        self.shortName = shortName
        self.defaultBaseURLString = defaultBaseURLString
        self.canonicalOrigin = canonicalOrigin
        self.defaultAPIStyle = defaultAPIStyle
        self.supportedAPIStyles = supportedAPIStyles
        self.acceptsStillImagesByDefault = acceptsStillImagesByDefault
        self.supportsOptionalLocalAPIToken = supportsOptionalLocalAPIToken
        self.ignoresDummyAPIKeyLocally = ignoresDummyAPIKeyLocally
        self.requiresAPIKey = requiresAPIKey
        self.requiresOllamaLocalityClassification = requiresOllamaLocalityClassification
        self.isAutoSelectedOnFirstLaunch = false
        self.isPromotedAsAppleFMFallback = false
        self.inlineAdvisoryNotice = inlineAdvisoryNotice
    }

    public var defaultCapabilities: CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: acceptsStillImagesByDefault,
            acceptsLiveAudio: false,
            acceptsLiveVideo: false,
            supportsModelSpeedTiers: [],
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: nil,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    /// Creates a passive `EndpointConfiguration` from this preset using canonical `127.0.0.1` loopback defaults.
    public func makeEndpointConfiguration(
        id: UUID = UUID(),
        displayName: String? = nil,
        modelIdentifier: String = "",
        apiStyle: OpenAIAPIStyle? = nil,
        visionOverride: Bool? = nil,
        structuredJSONOverride: Bool? = nil,
        externalRouteAcknowledged: Bool = false
    ) -> EndpointConfiguration {
        let resolvedStyle: OpenAIAPIStyle
        if let requested = apiStyle, supportedAPIStyles.contains(requested) {
            resolvedStyle = requested
        } else {
            resolvedStyle = defaultAPIStyle
        }

        return EndpointConfiguration(
            id: id,
            displayName: displayName ?? self.displayName,
            preset: preset,
            baseURLString: defaultBaseURLString,
            apiStyle: resolvedStyle,
            modelIdentifier: modelIdentifier,
            visionOverride: visionOverride,
            structuredJSONOverride: structuredJSONOverride,
            externalRouteAcknowledged: externalRouteAcknowledged
        )
    }

    /// Computes honest 4-field Provenance metadata for the preset before or after locality verification.
    ///
    /// For `Ollama`, provenance fails closed (`transmitsExternally == true` with external-hop warning)
    /// unless `ollamaLocalityStatus` is `.verifiedLocal`.
    public func defaultProvenance(
        ollamaLocalityStatus: OllamaLocalityStatus? = nil,
        activeCustomRuleCount: Int = 0,
        imageAttached: Bool = false
    ) -> ProvenanceBadge {
        let effectiveLocality: OllamaLocalityStatus?
        if requiresOllamaLocalityClassification {
            effectiveLocality = ollamaLocalityStatus ?? .externalUnverifiedRoute(
                reason: "Ollama model locality has not yet been verified."
            )
        } else {
            effectiveLocality = nil
        }

        let transmitsExternally: Bool
        let hopWarning: String?
        if let effectiveLocality {
            transmitsExternally = !effectiveLocality.isVerifiedLocal
            hopWarning = effectiveLocality.isVerifiedLocal ? nil : effectiveLocality.badgeLabel
        } else {
            transmitsExternally = false
            hopWarning = nil
        }

        var modalities: Set<TransmittedModality> = [
            .systemPrompt,
            .userTranscript,
            .axOcrCandidates
        ]
        if activeCustomRuleCount > 0 {
            modalities.insert(.customInstructions)
        }
        if imageAttached && acceptsStillImagesByDefault {
            modalities.insert(.stillImageROI)
        }

        let destinationLabel = "\(canonicalOrigin.host):\(canonicalOrigin.port)"
        return ProvenanceBadge(
            brainLabel: "\(shortName) -> \(destinationLabel)",
            payerLabel: transmitsExternally ? "User API Key" : "Local Hardware",
            transmittedModalities: modalities,
            transmitsExternally: transmitsExternally,
            activeCustomRuleCount: activeCustomRuleCount,
            externalHopWarning: hopWarning
        )
    }
}

public enum LocalRuntimePresets: Sendable {
    /// LM Studio (`http://127.0.0.1:1234/v1`): supports `/v1/responses` and `/v1/chat/completions`,
    /// vision input, and optional local API token (0.4.0+). Never auto-selected or promoted as an Apple FM substitute.
    public static let lmStudio = LocalRuntimePresetDescriptor(
        preset: .lmStudio,
        displayName: EndpointPreset.lmStudio.displayName,
        shortName: "LM Studio",
        defaultBaseURLString: "http://127.0.0.1:1234/v1",
        canonicalOrigin: CanonicalOrigin(scheme: "http", host: "127.0.0.1", port: 1234),
        defaultAPIStyle: .chatCompletions,
        supportedAPIStyles: [.responses, .chatCompletions],
        acceptsStillImagesByDefault: true,
        supportsOptionalLocalAPIToken: true,
        ignoresDummyAPIKeyLocally: false,
        requiresAPIKey: false,
        requiresOllamaLocalityClassification: false,
        inlineAdvisoryNotice: nil
    )

    /// Ollama (`http://127.0.0.1:11434/v1`): dummy SDK key ignored locally, but capable of relaying
    /// cloud-routed models over localhost; gated fail-closed by `OllamaLocalityClassifying`.
    public static let ollama = LocalRuntimePresetDescriptor(
        preset: .ollama,
        displayName: EndpointPreset.ollama.displayName,
        shortName: "Ollama",
        defaultBaseURLString: "http://127.0.0.1:11434/v1",
        canonicalOrigin: CanonicalOrigin(scheme: "http", host: "127.0.0.1", port: 11434),
        defaultAPIStyle: .chatCompletions,
        supportedAPIStyles: [.chatCompletions, .responses],
        acceptsStillImagesByDefault: true,
        supportsOptionalLocalAPIToken: false,
        ignoresDummyAPIKeyLocally: true,
        requiresAPIKey: false,
        requiresOllamaLocalityClassification: true,
        inlineAdvisoryNotice: "Ollama can relay cloud models over localhost; local weight digest verification is required before turns run without external-route acknowledgement."
    )

    /// MLX LM (`http://127.0.0.1:8080`): defaults `acceptsStillImages = false` (standard `mlx_lm.server`
    /// is text chat only and marked non-production by maintainers; missing HF weights download externally).
    public static let mlxLM = LocalRuntimePresetDescriptor(
        preset: .mlxLM,
        displayName: EndpointPreset.mlxLM.displayName,
        shortName: "MLX LM",
        defaultBaseURLString: "http://127.0.0.1:8080",
        canonicalOrigin: CanonicalOrigin(scheme: "http", host: "127.0.0.1", port: 8080),
        defaultAPIStyle: .chatCompletions,
        supportedAPIStyles: [.chatCompletions],
        acceptsStillImagesByDefault: false,
        supportsOptionalLocalAPIToken: false,
        ignoresDummyAPIKeyLocally: false,
        requiresAPIKey: false,
        requiresOllamaLocalityClassification: false,
        inlineAdvisoryNotice: "Standard mlx_lm.server is text-only (acceptsStillImages = false) and non-production; missing Hugging Face models trigger external weight downloads."
    )

    /// Passive catalogue of local runtime presets for the Model Picker.
    /// Never pre-selected on first launch and never used for automatic fallback.
    public static let all: [LocalRuntimePresetDescriptor] = [
        lmStudio,
        ollama,
        mlxLM
    ]

    public static func descriptor(for preset: EndpointPreset) -> LocalRuntimePresetDescriptor? {
        switch preset {
        case .lmStudio:
            return lmStudio
        case .ollama:
            return ollama
        case .mlxLM:
            return mlxLM
        case .appleFoundationModels, .openAICompatibleCustom, .codexCLI, .claudeCodeCLI,
             .anthropicAPI, .geminiAPI, .geminiVertexADC, .openCodeCLI:
            return nil
        }
    }

    public static func makeConfiguration(
        for preset: EndpointPreset,
        id: UUID = UUID(),
        displayName: String? = nil,
        modelIdentifier: String = "",
        apiStyle: OpenAIAPIStyle? = nil,
        visionOverride: Bool? = nil,
        structuredJSONOverride: Bool? = nil,
        externalRouteAcknowledged: Bool = false
    ) -> EndpointConfiguration? {
        guard let descriptor = descriptor(for: preset) else {
            return nil
        }
        return descriptor.makeEndpointConfiguration(
            id: id,
            displayName: displayName,
            modelIdentifier: modelIdentifier,
            apiStyle: apiStyle,
            visionOverride: visionOverride,
            structuredJSONOverride: structuredJSONOverride,
            externalRouteAcknowledged: externalRouteAcknowledged
        )
    }

    public static func isLoopbackOrigin(_ origin: CanonicalOrigin) -> Bool {
        switch origin.host {
        case "127.0.0.1", "localhost", "::1", "[::1]":
            return true
        default:
            return false
        }
    }

    /// Runs `OllamaLocalityClassifying` whenever `configuration` uses a preset requiring locality inspection.
    /// Fails closed to `.externalUnverifiedRoute` if the Ollama base URL is malformed.
    public static func classifyLocalityIfRequired(
        for configuration: EndpointConfiguration,
        using classifier: any OllamaLocalityClassifying
    ) async -> OllamaLocalityStatus? {
        let needsClassification = (configuration.preset == .ollama)
            || (descriptor(for: configuration.preset)?.requiresOllamaLocalityClassification == true)
        guard needsClassification else {
            return nil
        }

        let trimmedURL = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty,
              let baseURL = URL(string: trimmedURL),
              configuration.canonicalOrigin != nil else {
            return .externalUnverifiedRoute(reason: "Invalid Ollama endpoint base URL.")
        }

        return await classifier.classify(
            baseURL: baseURL,
            modelTag: configuration.modelIdentifier
        )
    }
}
