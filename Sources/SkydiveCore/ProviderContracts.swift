import CoreGraphics
import Foundation

public enum BackendID: Sendable, Equatable, Hashable, Codable {
    case appleFoundationModels
    case openAICompatible(endpointID: UUID)
    case codexCLI(endpointID: UUID)
    case claudeCodeCLI(endpointID: UUID)
    case anthropicAPI(endpointID: UUID)
    case geminiVertex(endpointID: UUID)
    case openCode(endpointID: UUID)

    public var identifierString: String {
        switch self {
        case .appleFoundationModels:
            return "appleFoundationModels"
        case .openAICompatible(let endpointID):
            return "openAICompatible:\(endpointID.uuidString.lowercased())"
        case .codexCLI(let endpointID):
            return "codexCLI:\(endpointID.uuidString.lowercased())"
        case .claudeCodeCLI(let endpointID):
            return "claudeCodeCLI:\(endpointID.uuidString.lowercased())"
        case .anthropicAPI(let endpointID):
            return "anthropicAPI:\(endpointID.uuidString.lowercased())"
        case .geminiVertex(let endpointID):
            return "geminiVertex:\(endpointID.uuidString.lowercased())"
        case .openCode(let endpointID):
            return "openCode:\(endpointID.uuidString.lowercased())"
        }
    }

    public var configuredEndpointID: UUID? {
        switch self {
        case .appleFoundationModels:
            return nil
        case .openAICompatible(let endpointID),
             .codexCLI(let endpointID),
             .claudeCodeCLI(let endpointID),
             .anthropicAPI(let endpointID),
             .geminiVertex(let endpointID),
             .openCode(let endpointID):
            return endpointID
        }
    }
}

public enum BackendLatencyClass: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case classADirectAPI
    case classBLocalOrFM
    case classCOfficialCLIRuntime
}

public enum StructuredOutputMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case generable
    case jsonSchema
    case toolCallJSON
    case promptValidatedJSON
}

public enum TokenCountingMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case exactRuntime
    case providerEndpoint
    case calibratedHeuristic
}

public struct CapabilityDescriptor: Sendable, Equatable, Hashable, Codable {
    public var acceptsText: Bool
    public var acceptsStillImages: Bool
    public var acceptsLiveAudio: Bool
    public var acceptsLiveVideo: Bool
    public var supportsModelSpeedTiers: [String]
    public var structuredOutput: StructuredOutputMode
    public var supportsStreaming: Bool
    public var contextWindowTokens: Int?
    public var tokenCounter: TokenCountingMode
    public var allowsConcurrentTurns: Bool

    public init(
        acceptsText: Bool = true,
        acceptsStillImages: Bool,
        acceptsLiveAudio: Bool = false,
        acceptsLiveVideo: Bool = false,
        supportsModelSpeedTiers: [String] = [],
        structuredOutput: StructuredOutputMode,
        supportsStreaming: Bool = true,
        contextWindowTokens: Int? = nil,
        tokenCounter: TokenCountingMode,
        allowsConcurrentTurns: Bool = true
    ) {
        self.acceptsText = acceptsText
        self.acceptsStillImages = acceptsStillImages
        self.acceptsLiveAudio = acceptsLiveAudio
        self.acceptsLiveVideo = acceptsLiveVideo
        self.supportsModelSpeedTiers = supportsModelSpeedTiers
        self.structuredOutput = structuredOutput
        self.supportsStreaming = supportsStreaming
        self.contextWindowTokens = contextWindowTokens
        self.tokenCounter = tokenCounter
        self.allowsConcurrentTurns = allowsConcurrentTurns
    }
}

public enum TransmittedModality: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case systemPrompt
    case customInstructions
    case userTranscript
    case axOcrCandidates
    case stillImageROI
}

public struct ProvenanceBadge: Sendable, Equatable, Hashable, Codable {
    public static let defaultMotorEnvironmentLabel = "Local Mac (AX + CGEvent)"

    public var brainLabel: String
    public var payerLabel: String
    public var transmittedModalities: Set<TransmittedModality>
    public var transmitsExternally: Bool
    public var activeCustomRuleCount: Int
    public var motorEnvironmentLabel: String
    public var externalHopWarning: String?
    public var formattedSentSummary: String
    public var vertexADCDisclosure: VertexADCStatusSummary?
    public var sourceEndpointID: UUID?

    public init(
        brainLabel: String,
        payerLabel: String,
        transmittedModalities: Set<TransmittedModality>,
        transmitsExternally: Bool,
        activeCustomRuleCount: Int = 0,
        motorEnvironmentLabel: String = ProvenanceBadge.defaultMotorEnvironmentLabel,
        externalHopWarning: String? = nil,
        formattedSentSummary: String? = nil,
        vertexADCDisclosure: VertexADCStatusSummary? = nil,
        sourceEndpointID: UUID? = nil
    ) {
        self.brainLabel = brainLabel
        self.payerLabel = payerLabel
        self.transmittedModalities = transmittedModalities
        self.transmitsExternally = transmitsExternally
        self.activeCustomRuleCount = activeCustomRuleCount
        self.motorEnvironmentLabel = motorEnvironmentLabel
        self.externalHopWarning = externalHopWarning
        self.formattedSentSummary = formattedSentSummary ?? Self.formatSentSummary(
            transmitsExternally: transmitsExternally,
            transmittedModalities: transmittedModalities,
            activeCustomRuleCount: activeCustomRuleCount
        )
        self.vertexADCDisclosure = vertexADCDisclosure
        self.sourceEndpointID = sourceEndpointID
    }

    public static let appleFoundationModelsDefault = ProvenanceBadge(
        brainLabel: "Apple FM -> This Mac",
        payerLabel: "Local Hardware",
        transmittedModalities: [],
        transmitsExternally: false,
        activeCustomRuleCount: 0
    )

    public static func formatSentSummary(
        transmitsExternally: Bool,
        transmittedModalities: Set<TransmittedModality>,
        activeCustomRuleCount: Int
    ) -> String {
        guard transmitsExternally else {
            return "0 bytes external"
        }
        guard !transmittedModalities.isEmpty || activeCustomRuleCount > 0 else {
            return "0 bytes external"
        }

        var parts: [String] = []
        if transmittedModalities.contains(.systemPrompt) || transmittedModalities.contains(.userTranscript) {
            parts.append("Text")
        }
        if activeCustomRuleCount > 0 && (transmittedModalities.contains(.customInstructions) || !parts.isEmpty) {
            let suffix = (activeCustomRuleCount == 1) ? "" : "s"
            parts.append("\(activeCustomRuleCount) Custom Rule\(suffix)")
        }
        if transmittedModalities.contains(.axOcrCandidates) {
            parts.append("AX/OCR")
        }

        if parts.isEmpty {
            if transmittedModalities.contains(.stillImageROI) {
                return "(+ROI Img)"
            }
            return "Payload"
        }

        var joined = parts.joined(separator: " + ")
        if transmittedModalities.contains(.stillImageROI) {
            joined += " (+ROI Img)"
        }
        return joined
    }
}

public struct PromptPayload: Sendable, Equatable, Codable {
    public var systemContract: String
    public var activeCustomRules: [String]
    public var stepHistorySummary: [String]
    public var userUtterance: String
    public var candidates: [CandidateElement]
    public var roiImagePNG: Data?
    public var roiImageDimsPx: CGSize?

    public init(
        systemContract: String,
        activeCustomRules: [String] = [],
        stepHistorySummary: [String] = [],
        userUtterance: String,
        candidates: [CandidateElement] = [],
        roiImagePNG: Data? = nil,
        roiImageDimsPx: CGSize? = nil
    ) {
        self.systemContract = systemContract
        self.activeCustomRules = activeCustomRules
        self.stepHistorySummary = stepHistorySummary
        self.userUtterance = userUtterance
        self.candidates = candidates
        self.roiImagePNG = roiImagePNG
        self.roiImageDimsPx = roiImageDimsPx
    }
}

public struct DecisionRequest: Sendable, Equatable, Codable {
    public var turnID: UUID
    public var snapshotEpoch: UInt64
    public var payload: PromptPayload
    public var activeLanguageCode: String
    public var maxResponseTokens: Int

    public init(
        turnID: UUID = UUID(),
        snapshotEpoch: UInt64,
        payload: PromptPayload,
        activeLanguageCode: String = "ja-JP",
        maxResponseTokens: Int = 320
    ) {
        self.turnID = turnID
        self.snapshotEpoch = snapshotEpoch
        self.payload = payload
        self.activeLanguageCode = activeLanguageCode
        self.maxResponseTokens = maxResponseTokens
    }
}

public enum DecisionStreamEvent: Sendable, Equatable, Codable {
    case replyPreviewDelta(String)
    case completed(StepDecision, promptTokens: Int)
}

public enum BackendReadiness: Sendable, Equatable, Hashable, Codable {
    case ready
    case unavailable(ModelUnavailableReason)
    case authRequired
    case quotaOrRateLimited(retryAfterSeconds: Int?)
    case networkError(String)
    case requiresExternalRouteAcknowledgement(OllamaLocalityStatus)
}

public enum ProviderError: Error, Sendable, Equatable, Codable {
    case modelUnavailable(ModelUnavailableReason)
    case authRequired
    case quotaOrRateLimited(retryAfterSeconds: TimeInterval?)
    case networkError(String)
    case crossOriginRedirectRefused(fromOrigin: String, toOrigin: String, statusCode: Int)
    case invalidStructuredOutput(String)
    case cancelled

    public static func clampedRetryAfterSeconds(_ raw: TimeInterval?) -> Int? {
        guard let raw, raw.isFinite, raw > 0 else { return nil }
        return Int(min(raw.rounded(.up), Double(Int32.max)))
    }

    public var pauseReason: PauseReason? {
        switch self {
        case .modelUnavailable(let reason):
            return .modelUnavailable(reason)
        case .authRequired:
            return .authRequired
        case .quotaOrRateLimited:
            return .quotaOrRateLimited
        case .networkError, .crossOriginRedirectRefused:
            return .networkError
        case .invalidStructuredOutput:
            return .targetAmbiguousOrStalled
        case .cancelled:
            return nil
        }
    }
}

public protocol ModelBackend: Sendable {
    var id: BackendID { get }
    var latencyClass: BackendLatencyClass { get }
    func probeReadiness() async -> BackendReadiness
    func capabilities() async -> CapabilityDescriptor
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge
    func countTokens(for payload: PromptPayload) async -> Int
    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error>
    func cancelActiveTurn() async
}

public protocol TurnScopedProvenanceProviding: Sendable {
    func provenance(forTurnID turnID: UUID, activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge
}
