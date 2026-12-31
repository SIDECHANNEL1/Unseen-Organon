import CoreFoundation
import Foundation
import Security
import SkydiveCore
import SkydiveProviders

// MARK: - Zero-Disk / Zero-Host-Keychain Fallbacks for Uninjected Orchestrator Contexts

/// In-memory `ProviderConfigurationStoring` fallback used when `SessionCoordinator` runs without an
/// injected disk store. Starts with `savedSelection == nil` (first-launch Apple FM default) and zero
/// promoted local-server presets.
public actor InMemoryProviderConfigurationStore: ProviderConfigurationStoring {
    private var savedSelection: SavedModelSelection?
    private var endpoints: [EndpointConfiguration]

    public init(
        initialSelection: SavedModelSelection? = nil,
        initialEndpoints: [EndpointConfiguration] = []
    ) {
        self.savedSelection = initialSelection
        self.endpoints = initialEndpoints
    }

    public func loadSavedSelection() async -> SavedModelSelection? {
        savedSelection
    }

    public func saveSelection(_ selection: SavedModelSelection) async throws {
        savedSelection = selection
    }

    public func loadEndpoints() async -> [EndpointConfiguration] {
        endpoints
    }

    public func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
        PersistedEndpointsLoadResult(endpoints: endpoints, errorDescription: nil)
    }

    public func loadSavedSelectionResult() async -> PersistedSelectionLoadResult {
        PersistedSelectionLoadResult(selection: savedSelection, errorDescription: nil)
    }

    public func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
        self.endpoints = endpoints
    }
}

private struct EphemeralFallbackKeychainClient: KeychainClient, Sendable {
    func add(_ attributes: CFDictionary) -> OSStatus {
        KeychainSecretStore.missingEntitlementStatus
    }

    func copyMatching(
        _ query: CFDictionary,
        result: UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus {
        KeychainSecretStore.missingEntitlementStatus
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        KeychainSecretStore.missingEntitlementStatus
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        KeychainSecretStore.missingEntitlementStatus
    }
}

/// Default `ModelBackendBuilding` fallback used when `SessionCoordinator` is constructed without an
/// explicit builder. Never auto-selects or promotes `LM Studio` or any external endpoint.
public protocol KeychainReadableBackendBuilding: ModelBackendBuilding {
    func loadAPIKey(for originURL: URL) async throws -> String?
}

extension LiveModelBackendBuilder: KeychainReadableBackendBuilding {}

public actor DefaultOrchestratorBackendBuilder: KeychainReadableBackendBuilding {
    private let appleFMFactory: @Sendable () -> any ModelBackend
    private let secretStore: KeychainSecretStore

    public init(
        appleFMFactory: @escaping @Sendable () -> any ModelBackend = { AppleFMBackend() },
        keychainClient: any KeychainClient = SystemKeychainClient()
    ) {
        self.appleFMFactory = appleFMFactory
        self.secretStore = KeychainSecretStore(client: keychainClient)
    }

    public static func makeSessionIsolated(
        appleFMFactory: @escaping @Sendable () -> any ModelBackend
    ) -> DefaultOrchestratorBackendBuilder {
        DefaultOrchestratorBackendBuilder(
            appleFMFactory: appleFMFactory,
            keychainClient: EphemeralFallbackKeychainClient()
        )
    }

    public func makeBackend(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> any ModelBackend {
        switch selection {
        case .appleFoundationModels:
            return appleFMFactory()

        case .configuredEndpoint(let endpointID):
            guard let config = endpoints.first(where: { $0.id == endpointID }) else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            if config.preset == .codexCLI {
                return CodexAppServerBackend(configuration: config)
            }
            if config.preset == .claudeCodeCLI {
                return ClaudeCodeHostBackend(configuration: config)
            }
            return OpenAICompatibleBackend(
                configuration: config,
                secretStore: secretStore,
                requiresAPIKey: false
            )
        }
    }

    public func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
        try await secretStore.storeAPIKey(apiKey, for: originURL)
    }

    public func clearAPIKey(for originURL: URL) async throws {
        try await secretStore.clearAPIKey(for: originURL)
    }

    public func loadAPIKey(for originURL: URL) async throws -> String? {
        try await secretStore.loadAPIKey(for: originURL)
    }

    public func currentKeychainMode() async -> KeychainPersistenceMode {
        await secretStore.currentKeychainMode()
    }
}

// MARK: - Fail-Closed Unavailable Backend Wrapper (Zero Silent Fallback)

/// Represents an explicitly selected backend whose construction failed (for example, a persisted
/// `endpointID` missing from `endpoints` or an invalid runtime configuration), failing closed on
/// readiness probes and turn attempts with zero silent fallback to Apple FM or any other model.
public struct FailClosedUnavailableModelBackend: ModelBackend, Sendable {
    public let id: BackendID
    public let latencyClass: BackendLatencyClass

    private let readinessState: BackendReadiness
    private let turnError: ProviderError
    private let baseBadge: ProvenanceBadge
    private let acceptsVision: Bool

    public init(
        selection: SavedModelSelection,
        endpoint: EndpointConfiguration?,
        failure: any Error
    ) {
        switch selection {
        case .appleFoundationModels:
            self.id = .appleFoundationModels
            self.latencyClass = .classBLocalOrFM
            self.acceptsVision = true
            self.baseBadge = .appleFoundationModelsDefault

        case .configuredEndpoint(let endpointID):
            if let endpoint, endpoint.preset == .codexCLI {
                self.id = .codexCLI(endpointID: endpointID)
                self.latencyClass = .classCOfficialCLIRuntime
                self.acceptsVision = endpoint.effectiveAcceptsStillImages
                let trimmedModel = endpoint.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                let modelDisplay = trimmedModel.isEmpty ? "gpt-5.4" : trimmedModel
                self.baseBadge = ProvenanceBadge(
                    brainLabel: "Codex CLI (\(modelDisplay)) -> OpenAI (ChatGPT)",
                    payerLabel: "ChatGPT Subscription (Codex CLI)",
                    transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                    transmitsExternally: true,
                    activeCustomRuleCount: 0,
                    sourceEndpointID: endpointID
                )
            } else if let endpoint, endpoint.preset == .claudeCodeCLI {
                self.id = .claudeCodeCLI(endpointID: endpointID)
                self.latencyClass = .classCOfficialCLIRuntime
                self.acceptsVision = endpoint.effectiveAcceptsStillImages
                let trimmedModel = endpoint.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                let modelDisplay = trimmedModel.isEmpty ? "sonnet" : trimmedModel
                self.baseBadge = ProvenanceBadge(
                    brainLabel: "Claude Code CLI (\(modelDisplay)) -> Anthropic (Claude)",
                    payerLabel: "Claude Subscription (Claude Code CLI)",
                    transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                    transmitsExternally: true,
                    activeCustomRuleCount: 0,
                    sourceEndpointID: endpointID
                )
            } else if let endpoint, endpoint.preset == .anthropicAPI {
                self.id = .anthropicAPI(endpointID: endpointID)
                self.latencyClass = .classADirectAPI
                self.acceptsVision = endpoint.effectiveAcceptsStillImages
                let modelDisplay = endpoint.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                let host = endpoint.canonicalOrigin?.host ?? "api.anthropic.com"
                self.baseBadge = ProvenanceBadge(
                    brainLabel: "Anthropic API (\(modelDisplay.isEmpty ? "unset" : modelDisplay)) -> \(host)",
                    payerLabel: "User API Key",
                    transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                    transmitsExternally: true,
                    activeCustomRuleCount: 0,
                    sourceEndpointID: endpointID
                )
            } else if let endpoint, endpoint.preset == .geminiAPI || endpoint.preset == .geminiVertexADC {
                self.id = .geminiVertex(endpointID: endpointID)
                self.latencyClass = .classADirectAPI
                self.acceptsVision = endpoint.effectiveAcceptsStillImages
                let isVertex = (endpoint.preset == .geminiVertexADC)
                let loc = (endpoint.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let host = isVertex
                    ? (loc == "global" ? "aiplatform.googleapis.com" : (loc.isEmpty ? "aiplatform.googleapis.com" : "\(loc)-aiplatform.googleapis.com"))
                    : (endpoint.canonicalOrigin?.host ?? "generativelanguage.googleapis.com")
                self.baseBadge = ProvenanceBadge(
                    brainLabel: "\(isVertex ? "Vertex AI" : "Gemini API") -> \(host)",
                    payerLabel: isVertex ? "Google Cloud Billing (Vertex ADC)" : "User API Key",
                    transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                    transmitsExternally: true,
                    activeCustomRuleCount: 0,
                    sourceEndpointID: endpointID
                )
            } else if let endpoint, endpoint.preset == .openCodeCLI {
                self.id = .openCode(endpointID: endpointID)
                self.latencyClass = .classCOfficialCLIRuntime
                self.acceptsVision = endpoint.effectiveAcceptsStillImages
                self.baseBadge = ProvenanceBadge(
                    brainLabel: "OpenCode (127.0.0.1) -> Unverified (Preflight Pending)",
                    payerLabel: "OpenCode / Upstream Unverified (Preflight Pending)",
                    transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
                    transmitsExternally: true,
                    activeCustomRuleCount: 0,
                    externalHopWarning: "External via OpenCode (Unverified — Preflight Pending)",
                    sourceEndpointID: endpointID
                )
            } else if let endpoint {
                self.id = .openAICompatible(endpointID: endpointID)
                let isLocalOrigin = (endpoint.canonicalOrigin?.host == "127.0.0.1")
                    || (endpoint.canonicalOrigin?.host == "localhost")
                let transmitsExternally = !isLocalOrigin || (endpoint.preset == .ollama)
                self.latencyClass = transmitsExternally ? .classADirectAPI : .classBLocalOrFM
                self.acceptsVision = endpoint.effectiveAcceptsStillImages

                let destination: String
                if let origin = endpoint.canonicalOrigin {
                    destination = "\(origin.host):\(origin.port)"
                } else {
                    destination = "unconfigured-origin"
                }
                let trimmedName = endpoint.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let brainName = trimmedName.isEmpty ? "Configured Endpoint" : trimmedName
                self.baseBadge = ProvenanceBadge(
                    brainLabel: "\(brainName) -> \(destination)",
                    payerLabel: transmitsExternally ? "User API Key" : "Local Hardware",
                    transmittedModalities: transmitsExternally
                        ? [.systemPrompt, .userTranscript, .axOcrCandidates]
                        : [],
                    transmitsExternally: transmitsExternally,
                    activeCustomRuleCount: 0,
                    sourceEndpointID: endpointID
                )
            } else {
                self.id = .openAICompatible(endpointID: endpointID)
                self.latencyClass = .classBLocalOrFM
                self.acceptsVision = false
                self.baseBadge = ProvenanceBadge(
                    brainLabel: "Missing Endpoint -> unavailable",
                    payerLabel: "Unconfigured",
                    transmittedModalities: [],
                    transmitsExternally: false,
                    activeCustomRuleCount: 0,
                    sourceEndpointID: endpointID
                )
            }
        }

        let (mappedReadiness, mappedError) = Self.mapFailure(failure)
        self.readinessState = mappedReadiness
        self.turnError = mappedError
    }

    public func probeReadiness() async -> BackendReadiness {
        readinessState
    }

    public func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: acceptsVision,
            structuredOutput: (id == .appleFoundationModels) ? .generable : .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: nil,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: id != .appleFoundationModels
        )
    }

    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var badge = baseBadge
        badge.activeCustomRuleCount = activeCustomRuleCount
        if activeCustomRuleCount > 0 && badge.transmitsExternally {
            badge.transmittedModalities.insert(.customInstructions)
        }
        if imageAttached && acceptsVision && badge.transmitsExternally {
            badge.transmittedModalities.insert(.stillImageROI)
        }
        badge.formattedSentSummary = ProvenanceBadge.formatSentSummary(
            transmitsExternally: badge.transmitsExternally,
            transmittedModalities: badge.transmittedModalities,
            activeCustomRuleCount: activeCustomRuleCount
        )
        return badge
    }

    public func countTokens(for payload: PromptPayload) async -> Int {
        ContextBudgeter.estimateTokensHeuristically(for: payload)
    }

    public func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        let errorToThrow = turnError
        return AsyncThrowingStream { continuation in
            if abortToken.isAborted {
                continuation.finish(throwing: ProviderError.cancelled)
            } else {
                continuation.finish(throwing: errorToThrow)
            }
        }
    }

    public func cancelActiveTurn() async {}

    private static func mapFailure(_ error: any Error) -> (BackendReadiness, ProviderError) {
        if let providerError = error as? ProviderError {
            switch providerError {
            case .modelUnavailable(let reason):
                return (.unavailable(reason), providerError)
            case .authRequired:
                return (.authRequired, providerError)
            case .networkError(let detail):
                return (.networkError(detail), providerError)
            case .crossOriginRedirectRefused(_, _, let code):
                return (.networkError("Cross-origin redirect (\(code)) refused."), providerError)
            case .quotaOrRateLimited(let retry):
                return (.quotaOrRateLimited(retryAfterSeconds: ProviderError.clampedRetryAfterSeconds(retry)), providerError)
            case .invalidStructuredOutput, .cancelled:
                return (
                    .unavailable(.runtimeMissingOrInvalid),
                    .modelUnavailable(.runtimeMissingOrInvalid)
                )
            }
        }
        if let unavailableReason = error as? ModelUnavailableReason {
            return (.unavailable(unavailableReason), .modelUnavailable(unavailableReason))
        }
        return (
            .unavailable(.runtimeMissingOrInvalid),
            .modelUnavailable(.runtimeMissingOrInvalid)
        )
    }
}

// MARK: - Model Switch Resolution & State Transition Contracts

public struct CoordinatorAdoptedModelState: Sendable, Equatable {
    public let selection: SavedModelSelection
    public let activeEndpoint: EndpointConfiguration?
    public let activeEndpointKeyRevision: UInt64
    public let isFirstLaunchDefault: Bool
    public let directInjectedBackendToken: UUID?
    public let activeOllamaLocality: OllamaLocalityStatus?

    public init(
        selection: SavedModelSelection,
        activeEndpoint: EndpointConfiguration?,
        activeEndpointKeyRevision: UInt64,
        isFirstLaunchDefault: Bool = true,
        directInjectedBackendToken: UUID? = nil,
        activeOllamaLocality: OllamaLocalityStatus? = nil
    ) {
        self.selection = selection
        self.activeEndpoint = activeEndpoint
        self.activeEndpointKeyRevision = activeEndpointKeyRevision
        self.isFirstLaunchDefault = isFirstLaunchDefault
        self.directInjectedBackendToken = directInjectedBackendToken
        self.activeOllamaLocality = activeOllamaLocality
    }
}

public struct ModelSwitchResolution: Sendable {
    public let selection: SavedModelSelection
    public let isFirstLaunchDefault: Bool
    public let endpoints: [EndpointConfiguration]
    public let backend: any ModelBackend
    public let provenanceBadge: ProvenanceBadge
    public let rawProvenanceBadge: ProvenanceBadge?
    public let ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]
    public let keychainPersistenceMode: KeychainPersistenceMode
    public let effectiveReadiness: BackendReadiness
    public let underlyingUnacknowledgedRouteReadiness: BackendReadiness?
    public let endpointKeyRevisions: [UUID: UInt64]
    public let endpointActiveOriginKeyRevisions: [UUID: UInt64]
    public let controllerStateVersion: UInt64
    public let selectionStateVersion: UInt64
    public let directInjectedBackendToken: UUID?
    public let hasLoadedPersistedEndpoints: Bool
    public let hasLoadedPersistedSelection: Bool
    public let hasExplicitSelectionMutation: Bool
    public let hasPendingEndpointsConvergence: Bool
    public let endpointsConvergenceSequence: UInt64
    public let ollamaLocalityObservationSequences: [UUID: UInt64]
    public let keychainModeObservationSequence: UInt64
    public let isOllamaRouteMismatch: Bool
    public let backendOllamaRoute: OllamaRouteDescriptor?
    public let backendIndependentExternalOllamaLocality: OllamaLocalityStatus?
    public let backendReadinessObservationSequence: UInt64?

    public init(
        selection: SavedModelSelection,
        isFirstLaunchDefault: Bool,
        endpoints: [EndpointConfiguration],
        backend: any ModelBackend,
        provenanceBadge: ProvenanceBadge,
        rawProvenanceBadge: ProvenanceBadge? = nil,
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        keychainPersistenceMode: KeychainPersistenceMode,
        effectiveReadiness: BackendReadiness,
        underlyingUnacknowledgedRouteReadiness: BackendReadiness? = nil,
        endpointKeyRevisions: [UUID: UInt64] = [:],
        endpointActiveOriginKeyRevisions: [UUID: UInt64] = [:],
        controllerStateVersion: UInt64 = 0,
        selectionStateVersion: UInt64 = 0,
        directInjectedBackendToken: UUID? = nil,
        hasLoadedPersistedEndpoints: Bool = true,
        hasLoadedPersistedSelection: Bool = true,
        hasExplicitSelectionMutation: Bool = false,
        hasPendingEndpointsConvergence: Bool = false,
        endpointsConvergenceSequence: UInt64 = 0,
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:],
        keychainModeObservationSequence: UInt64 = 0,
        isOllamaRouteMismatch: Bool = false,
        backendOllamaRoute: OllamaRouteDescriptor? = nil,
        backendIndependentExternalOllamaLocality: OllamaLocalityStatus? = nil,
        backendReadinessObservationSequence: UInt64? = nil
    ) {
        self.selection = selection
        self.isFirstLaunchDefault = isFirstLaunchDefault
        self.endpoints = endpoints
        self.backend = backend
        self.provenanceBadge = provenanceBadge
        self.rawProvenanceBadge = rawProvenanceBadge
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.keychainPersistenceMode = keychainPersistenceMode
        self.effectiveReadiness = effectiveReadiness
        self.underlyingUnacknowledgedRouteReadiness = underlyingUnacknowledgedRouteReadiness
        self.endpointKeyRevisions = endpointKeyRevisions
        self.endpointActiveOriginKeyRevisions = endpointActiveOriginKeyRevisions
        self.controllerStateVersion = controllerStateVersion
        self.selectionStateVersion = selectionStateVersion
        self.directInjectedBackendToken = directInjectedBackendToken
        self.hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints
        self.hasLoadedPersistedSelection = hasLoadedPersistedSelection
        self.hasExplicitSelectionMutation = hasExplicitSelectionMutation
        self.hasPendingEndpointsConvergence = hasPendingEndpointsConvergence
        self.endpointsConvergenceSequence = endpointsConvergenceSequence
        self.ollamaLocalityObservationSequences = ollamaLocalityObservationSequences
        self.keychainModeObservationSequence = keychainModeObservationSequence
        self.isOllamaRouteMismatch = isOllamaRouteMismatch
        self.backendOllamaRoute = backendOllamaRoute
        self.backendIndependentExternalOllamaLocality = backendIndependentExternalOllamaLocality
        self.backendReadinessObservationSequence = backendReadinessObservationSequence
    }
}

public struct EndpointUpsertOutcome: Sendable {
    public let endpoints: [EndpointConfiguration]
    public let updatedConfiguration: EndpointConfiguration
    public let didClearPreviousOriginKey: Bool
    public let keychainPersistenceMode: KeychainPersistenceMode
    public let ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]
    public let activeSelectionResolution: ModelSwitchResolution?
    public let endpointKeyRevisions: [UUID: UInt64]
    public let endpointActiveOriginKeyRevisions: [UUID: UInt64]
    public let controllerStateVersion: UInt64
    public let selectionStateVersion: UInt64
    public let hasLoadedPersistedEndpoints: Bool
    public let hasPendingEndpointsConvergence: Bool
    public let endpointsConvergenceSequence: UInt64
    public let ollamaLocalityObservationSequences: [UUID: UInt64]
    public let keychainModeObservationSequence: UInt64

    public init(
        endpoints: [EndpointConfiguration],
        updatedConfiguration: EndpointConfiguration,
        didClearPreviousOriginKey: Bool,
        keychainPersistenceMode: KeychainPersistenceMode,
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        activeSelectionResolution: ModelSwitchResolution?,
        endpointKeyRevisions: [UUID: UInt64] = [:],
        endpointActiveOriginKeyRevisions: [UUID: UInt64] = [:],
        controllerStateVersion: UInt64 = 0,
        selectionStateVersion: UInt64 = 0,
        hasLoadedPersistedEndpoints: Bool = true,
        hasPendingEndpointsConvergence: Bool = false,
        endpointsConvergenceSequence: UInt64 = 0,
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:],
        keychainModeObservationSequence: UInt64 = 0
    ) {
        self.endpoints = endpoints
        self.updatedConfiguration = updatedConfiguration
        self.didClearPreviousOriginKey = didClearPreviousOriginKey
        self.keychainPersistenceMode = keychainPersistenceMode
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.activeSelectionResolution = activeSelectionResolution
        self.endpointKeyRevisions = endpointKeyRevisions
        self.endpointActiveOriginKeyRevisions = endpointActiveOriginKeyRevisions
        self.controllerStateVersion = controllerStateVersion
        self.selectionStateVersion = selectionStateVersion
        self.hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints
        self.hasPendingEndpointsConvergence = hasPendingEndpointsConvergence
        self.endpointsConvergenceSequence = endpointsConvergenceSequence
        self.ollamaLocalityObservationSequences = ollamaLocalityObservationSequences
        self.keychainModeObservationSequence = keychainModeObservationSequence
    }
}

public struct ExternalRouteAcknowledgementOutcome: Sendable {
    public let endpoints: [EndpointConfiguration]
    public let didAcknowledge: Bool
    public let ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]
    public let activeSelectionResolution: ModelSwitchResolution?
    public let endpointKeyRevisions: [UUID: UInt64]
    public let endpointActiveOriginKeyRevisions: [UUID: UInt64]
    public let controllerStateVersion: UInt64
    public let selectionStateVersion: UInt64
    public let keychainPersistenceMode: KeychainPersistenceMode
    public let hasLoadedPersistedEndpoints: Bool
    public let hasPendingEndpointsConvergence: Bool
    public let endpointsConvergenceSequence: UInt64
    public let ollamaLocalityObservationSequences: [UUID: UInt64]
    public let keychainModeObservationSequence: UInt64

    public init(
        endpoints: [EndpointConfiguration],
        didAcknowledge: Bool,
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        activeSelectionResolution: ModelSwitchResolution?,
        endpointKeyRevisions: [UUID: UInt64] = [:],
        endpointActiveOriginKeyRevisions: [UUID: UInt64] = [:],
        controllerStateVersion: UInt64 = 0,
        selectionStateVersion: UInt64 = 0,
        keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain,
        hasLoadedPersistedEndpoints: Bool = true,
        hasPendingEndpointsConvergence: Bool = false,
        endpointsConvergenceSequence: UInt64 = 0,
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:],
        keychainModeObservationSequence: UInt64 = 0
    ) {
        self.endpoints = endpoints
        self.didAcknowledge = didAcknowledge
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.activeSelectionResolution = activeSelectionResolution
        self.endpointKeyRevisions = endpointKeyRevisions
        self.endpointActiveOriginKeyRevisions = endpointActiveOriginKeyRevisions
        self.controllerStateVersion = controllerStateVersion
        self.selectionStateVersion = selectionStateVersion
        self.keychainPersistenceMode = keychainPersistenceMode
        self.hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints
        self.hasPendingEndpointsConvergence = hasPendingEndpointsConvergence
        self.endpointsConvergenceSequence = endpointsConvergenceSequence
        self.ollamaLocalityObservationSequences = ollamaLocalityObservationSequences
        self.keychainModeObservationSequence = keychainModeObservationSequence
    }
}

public struct DirectBackendInjectionSnapshot: Sendable {
    public let applied: Bool
    public let controllerStateVersion: UInt64
    public let selectionStateVersion: UInt64
    public let endpoints: [EndpointConfiguration]
    public let endpointKeyRevisions: [UUID: UInt64]
    public let endpointActiveOriginKeyRevisions: [UUID: UInt64]
    public let directInjectedBackendToken: UUID?
    public let ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]?
    public let keychainPersistenceMode: KeychainPersistenceMode?
    public let hasLoadedPersistedEndpoints: Bool
    public let hasPendingEndpointsConvergence: Bool
    public let endpointsConvergenceSequence: UInt64
    public let ollamaLocalityObservationSequences: [UUID: UInt64]
    public let keychainModeObservationSequence: UInt64

    public init(
        applied: Bool,
        controllerStateVersion: UInt64,
        selectionStateVersion: UInt64 = 0,
        endpoints: [EndpointConfiguration],
        endpointKeyRevisions: [UUID: UInt64] = [:],
        endpointActiveOriginKeyRevisions: [UUID: UInt64] = [:],
        directInjectedBackendToken: UUID? = nil,
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]? = nil,
        keychainPersistenceMode: KeychainPersistenceMode? = nil,
        hasLoadedPersistedEndpoints: Bool = true,
        hasPendingEndpointsConvergence: Bool = false,
        endpointsConvergenceSequence: UInt64 = 0,
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:],
        keychainModeObservationSequence: UInt64 = 0
    ) {
        self.applied = applied
        self.controllerStateVersion = controllerStateVersion
        self.selectionStateVersion = selectionStateVersion
        self.endpoints = endpoints
        self.endpointKeyRevisions = endpointKeyRevisions
        self.endpointActiveOriginKeyRevisions = endpointActiveOriginKeyRevisions
        self.directInjectedBackendToken = directInjectedBackendToken
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.keychainPersistenceMode = keychainPersistenceMode
        self.hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints
        self.hasPendingEndpointsConvergence = hasPendingEndpointsConvergence
        self.endpointsConvergenceSequence = endpointsConvergenceSequence
        self.ollamaLocalityObservationSequences = ollamaLocalityObservationSequences
        self.keychainModeObservationSequence = keychainModeObservationSequence
    }
}

public struct ModelStateSyncSnapshot: Sendable {
    public let controllerStateVersion: UInt64
    public let selectionStateVersion: UInt64
    public let endpoints: [EndpointConfiguration]
    public let endpointKeyRevisions: [UUID: UInt64]
    public let endpointActiveOriginKeyRevisions: [UUID: UInt64]
    public let ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]
    public let keychainPersistenceMode: KeychainPersistenceMode
    public let activeSelectionResolution: ModelSwitchResolution?
    public let hasLoadedPersistedEndpoints: Bool
    public let hasLoadedPersistedSelection: Bool
    public let hasExplicitSelectionMutation: Bool
    public let hasPendingEndpointsConvergence: Bool
    public let endpointsConvergenceSequence: UInt64
    public let ollamaLocalityObservationSequences: [UUID: UInt64]
    public let keychainModeObservationSequence: UInt64

    public init(
        controllerStateVersion: UInt64,
        selectionStateVersion: UInt64 = 0,
        endpoints: [EndpointConfiguration],
        endpointKeyRevisions: [UUID: UInt64] = [:],
        endpointActiveOriginKeyRevisions: [UUID: UInt64] = [:],
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        keychainPersistenceMode: KeychainPersistenceMode,
        activeSelectionResolution: ModelSwitchResolution?,
        hasLoadedPersistedEndpoints: Bool = true,
        hasLoadedPersistedSelection: Bool = true,
        hasExplicitSelectionMutation: Bool = false,
        hasPendingEndpointsConvergence: Bool = false,
        endpointsConvergenceSequence: UInt64 = 0,
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:],
        keychainModeObservationSequence: UInt64 = 0
    ) {
        self.controllerStateVersion = controllerStateVersion
        self.selectionStateVersion = selectionStateVersion
        self.endpoints = endpoints
        self.endpointKeyRevisions = endpointKeyRevisions
        self.endpointActiveOriginKeyRevisions = endpointActiveOriginKeyRevisions
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.keychainPersistenceMode = keychainPersistenceMode
        self.activeSelectionResolution = activeSelectionResolution
        self.hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints
        self.hasLoadedPersistedSelection = hasLoadedPersistedSelection
        self.hasExplicitSelectionMutation = hasExplicitSelectionMutation
        self.hasPendingEndpointsConvergence = hasPendingEndpointsConvergence
        self.endpointsConvergenceSequence = endpointsConvergenceSequence
        self.ollamaLocalityObservationSequences = ollamaLocalityObservationSequences
        self.keychainModeObservationSequence = keychainModeObservationSequence
    }
}

public struct PersistedEndpointsSnapshot: Sendable {
    public let endpoints: [EndpointConfiguration]
    public let endpointKeyRevisions: [UUID: UInt64]
    public let endpointActiveOriginKeyRevisions: [UUID: UInt64]
    public let ollamaLocalityStatuses: [UUID: OllamaLocalityStatus]
    public let keychainPersistenceMode: KeychainPersistenceMode
    public let hasLoadedPersistedEndpoints: Bool
    public let hasPendingEndpointsConvergence: Bool
    public let endpointsConvergenceSequence: UInt64
    public let ollamaLocalityObservationSequences: [UUID: UInt64]
    public let keychainModeObservationSequence: UInt64
    public let activeSelectionResolution: ModelSwitchResolution?
    public let controllerStateVersion: UInt64
    public let selection: SavedModelSelection?
    public let selectionStateVersion: UInt64
    public let directInjectedBackendToken: UUID?

    public init(
        endpoints: [EndpointConfiguration],
        endpointKeyRevisions: [UUID: UInt64] = [:],
        endpointActiveOriginKeyRevisions: [UUID: UInt64] = [:],
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        keychainPersistenceMode: KeychainPersistenceMode,
        hasLoadedPersistedEndpoints: Bool = true,
        hasPendingEndpointsConvergence: Bool = false,
        endpointsConvergenceSequence: UInt64 = 0,
        ollamaLocalityObservationSequences: [UUID: UInt64] = [:],
        keychainModeObservationSequence: UInt64 = 0,
        activeSelectionResolution: ModelSwitchResolution? = nil,
        controllerStateVersion: UInt64 = 0,
        selection: SavedModelSelection? = nil,
        selectionStateVersion: UInt64 = 0,
        directInjectedBackendToken: UUID? = nil
    ) {
        self.endpoints = endpoints
        self.endpointKeyRevisions = endpointKeyRevisions
        self.endpointActiveOriginKeyRevisions = endpointActiveOriginKeyRevisions
        self.ollamaLocalityStatuses = ollamaLocalityStatuses
        self.keychainPersistenceMode = keychainPersistenceMode
        self.hasLoadedPersistedEndpoints = hasLoadedPersistedEndpoints
        self.hasPendingEndpointsConvergence = hasPendingEndpointsConvergence
        self.endpointsConvergenceSequence = endpointsConvergenceSequence
        self.ollamaLocalityObservationSequences = ollamaLocalityObservationSequences
        self.keychainModeObservationSequence = keychainModeObservationSequence
        self.activeSelectionResolution = activeSelectionResolution
        self.controllerStateVersion = controllerStateVersion
        self.selection = selection
        self.selectionStateVersion = selectionStateVersion
        self.directInjectedBackendToken = directInjectedBackendToken
    }
}

public struct ModelSwitchTransitionDecision: Sendable, Equatable {
    public var shouldCancelActiveTurnAndFlushMotor: Bool
    public var nextSessionState: SessionState
    public var requiresFreshObservationOnResume: Bool

    public init(
        shouldCancelActiveTurnAndFlushMotor: Bool,
        nextSessionState: SessionState,
        requiresFreshObservationOnResume: Bool
    ) {
        self.shouldCancelActiveTurnAndFlushMotor = shouldCancelActiveTurnAndFlushMotor
        self.nextSessionState = nextSessionState
        self.requiresFreshObservationOnResume = requiresFreshObservationOnResume
    }

    /// Evaluates the canonical `SessionState` transition for an explicit user model selection (`DESIGN.md` §6.3, §6.4):
    /// - Mid-task (`.thinking` or `.acting`): cancels active turn, flushes motor queue, enters `.paused(.modelChanged)`.
    /// - Paused (`.paused(...)`) when switching to a different model: cancels lingering state, enters `.paused(.modelChanged)`.
    /// - Resting (`.idle`, `.listening`, `.muted`, `.stopped`): enters a degraded `.paused` state immediately if the
    ///   selected model is unavailable, requires sign-in, fails network checks, or requires Ollama external-route
    ///   acknowledgement; otherwise preserves `restingFallbackState`.
    public static func evaluate(
        previousState: SessionState,
        previousSelection: SavedModelSelection,
        previousBackendID: BackendID,
        newSelection: SavedModelSelection,
        newBackendID: BackendID,
        newBackendReadiness: BackendReadiness,
        restingFallbackState: SessionState
    ) -> ModelSwitchTransitionDecision {
        let wasTurnInFlight = (previousState == .thinking || previousState == .acting)
        let wasPaused = previousState.isPaused
        let didChangeModel = (newSelection != previousSelection) || (newBackendID != previousBackendID)

        if wasTurnInFlight || (wasPaused && didChangeModel) {
            return ModelSwitchTransitionDecision(
                shouldCancelActiveTurnAndFlushMotor: true,
                nextSessionState: .paused(.modelChanged),
                requiresFreshObservationOnResume: true
            )
        }

        if let blockingState = SystemReadinessController.sessionState(for: newBackendReadiness) {
            return ModelSwitchTransitionDecision(
                shouldCancelActiveTurnAndFlushMotor: false,
                nextSessionState: blockingState,
                requiresFreshObservationOnResume: blockingState == .paused(.modelChanged)
            )
        }

        let targetRestingState = wasPaused ? restingFallbackState : previousState
        return ModelSwitchTransitionDecision(
            shouldCancelActiveTurnAndFlushMotor: false,
            nextSessionState: targetRestingState,
            requiresFreshObservationOnResume: false
        )
    }
}

// MARK: - ModelSwitchController Actor

/// Coordinates first-launch Apple FM defaulting vs persisted user model selection, origin-pinned
/// endpoint updates, Ollama external-route acknowledgements, and fail-closed backend instantiation
/// (`DESIGN.md` §3.2, §3.5.3, §6.3, §6.4, `M1_PLAN.md` §3.2 WS-9).
public actor ModelSwitchController {
    private let configurationStore: any ProviderConfigurationStoring
    private let backendBuilder: any ModelBackendBuilding

    public private(set) var hasLoadedPersistedConfiguration: Bool = false
    private var hasLoadedPersistedEndpoints: Bool = false
    private var inFlightLoadEndpointsTask: Task<PersistedEndpointsLoadResult, Never>? = nil
    private var inFlightDirectUpsertLoadEndpointsTask: Task<PersistedEndpointsLoadResult, Never>? = nil
    public private(set) var lastEndpointsLoadErrorDescription: String? = nil
    public private(set) var lastSelectionLoadErrorDescription: String? = nil
    private var needsPersistAfterEndpointsLoad: Bool = false
    private var hasLoadedPersistedSelection: Bool = false
    private var hasExplicitSelectionMutation: Bool = false
    public private(set) var isFirstLaunchDefault: Bool = true
    public private(set) var currentSelection: SavedModelSelection = .appleFoundationModels
    public private(set) var endpoints: [EndpointConfiguration] = []
    public private(set) var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    private var nextKeychainModeSequence: UInt64 = 0
    private var latestKeychainModeSequence: UInt64 = 0
    public private(set) var stateVersion: UInt64 = 0
    public private(set) var lastSelectionPersistenceErrorDescription: String? = nil
    public private(set) var lastEndpointsPersistenceErrorDescription: String? = nil
    public private(set) var lastKeychainErrorDescription: String? = nil
    private enum KeychainErrorOperationKind: Sendable, Equatable, Hashable {
        case directMutation
        case deferredFlush
        case orphanCleanup
    }

    private struct ActiveKeychainError: Sendable, Equatable {
        let originKey: String
        let kind: KeychainErrorOperationKind
        let operationID: UUID
        let errorSequence: UInt64
        let operationSequence: UInt64?
        let internalOrder: UInt64
        let message: String
    }

    private var activeKeychainErrors: [ActiveKeychainError] = []
    private var keychainErrorSequenceCounter: UInt64 = 0
    public var lastPersistenceErrorDescription: String? {
        lastSelectionPersistenceErrorDescription ?? lastEndpointsPersistenceErrorDescription
    }
    private var directInjectedBackend: (token: UUID, backend: any ModelBackend, injectedAtKeyOrder: UInt64)? = nil
    private var preLoadCommittedKeyMutationsByOrigin: [CanonicalOrigin: (commitOrder: UInt64, notifiedEndpointIDs: Set<UUID>)] = [:]
    private var latestSelectionSequence: UInt64 = 0
    private enum PendingUnloadedEndpointOperation: Sendable {
        case fullUpsert(
            EndpointConfiguration,
            deferredKeyOperation: PendingDeferredKeyOperation?
        )
        case insertOnlyIfAbsent(
            EndpointConfiguration,
            deferredAPIKey: String?,
            operationSequence: UInt64?,
            internalOrder: UInt64?
        )
        case deferredKeyOperation(PendingDeferredKeyOperation)
        case capabilityOverride(
            endpointID: UUID,
            fallbackConfiguration: EndpointConfiguration,
            visionOverride: Bool?,
            structuredJSONOverride: Bool?
        )
        case externalRouteAck(
            endpointID: UUID,
            expectedRoute: OllamaRouteDescriptor
        )
    }

    private struct PendingDeferredKeyOperation: Sendable {
        let id: UUID = UUID()
        let endpointID: UUID
        let canonicalOrigin: CanonicalOrigin
        let storageURL: URL
        let trimmedAPIKey: String
        let operationSequence: UInt64?
        let internalOrder: UInt64
        var allowClearWhenShared: Bool
    }

    private var mutatedEndpointIDs: Set<UUID> = []
    private var pendingUnloadedEndpointOperations: [PendingUnloadedEndpointOperation] = []
    private var pendingDeferredKeyOperations: [PendingDeferredKeyOperation] = []
    private var inFlightDeferredKeyFlushTask: Task<Bool, Never>? = nil
    private var inFlightDeferredKeyFlushToken: UUID? = nil
    private var pendingOrphanOriginCandidates: Set<CanonicalOrigin> = []
    private var pendingOrphanAffectedEndpointIDsByOrigin: [CanonicalOrigin: Set<UUID>] = [:]
    private var lastPersistedEndpointsSnapshot: [EndpointConfiguration]? = nil
    private var lastPersistedEndpointMutationVersion: UInt64 = 0
    private var activeInFlightSaveEndpointsCount: Int = 0
    private var activeInFlightOrphanCleanupCount: Int = 0
    private var endpointsConvergenceSequence: UInt64 = 0
    private var nextSaveEndpointsEpoch: UInt64 = 0
    private var lastStaleSaveCompletionEpoch: UInt64 = 0
    private var lastCleanPersistedSaveStartEpoch: UInt64 = 0
    private var orphanClearSequence: UInt64 = 0
    private var lastClearedOrphanOriginSequenceByOrigin: [CanonicalOrigin: UInt64] = [:]
    private var latestEndpointOperationSequenceByID: [UUID: UInt64] = [:]
    private var latestVisionOverrideSequenceByID: [UUID: UInt64] = [:]
    private var latestStructuredJSONOverrideSequenceByID: [UUID: UInt64] = [:]
    private var latestAckSequenceByID: [UUID: UInt64] = [:]
    private var maxObservedExplicitSequenceByOrigin: [String: UInt64] = [:]
    private var latestSequencedOriginKeyByOrigin: [String: (sequence: UInt64, internalOrder: UInt64)] = [:]
    private var internalOriginKeyOrderCounter: UInt64 = 0
    private var latestInternalOriginKeyOrderByOrigin: [String: UInt64] = [:]
    private var latestUnsequencedOriginKeyOrderByOrigin: [String: UInt64] = [:]
    private var endpointMutationVersion: UInt64 = 0
    private enum PreviousKeySnapshot: Sendable {
        case absent
        case value(String)
        case unreadable
    }
    private struct PendingKeychainRollback: Sendable {
        let originKey: String
        let origin: CanonicalOrigin
        let storageURL: URL
        let previousKey: PreviousKeySnapshot
        let mutationVersion: UInt64
        let operationSequence: UInt64?
        let internalOrder: UInt64
    }
    private var pendingKeychainRollbacks: [PendingKeychainRollback] = []

    private func capturePreviousKeySnapshot(for storageURL: URL) async -> PreviousKeySnapshot? {
        guard let readable = backendBuilder as? any KeychainReadableBackendBuilding else { return nil }
        do {
            if let loaded = try await readable.loadAPIKey(for: storageURL), !loaded.isEmpty {
                return .value(loaded)
            }
            return .absent
        } catch {
            return .unreadable
        }
    }
    private var endpointKeyRevisionByID: [UUID: UInt64] = [:]
    private var endpointActiveOriginKeyRevisionByID: [UUID: UInt64] = [:]
    private var endpointKeyRevisionVersion: UInt64 = 0
    private var selectionPersistenceVersion: UInt64 = 0
    private var selectionStateVersion: UInt64 = 0
    private var latestExplicitlyPersistedSelection: SavedModelSelection? = nil
    private var lockedEndpointIDs: Set<UUID> = []
    private var endpointLockWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var lockedOriginStrings: Set<String> = []
    private var originLockWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    internal var onOriginLockContentionForTesting: (@Sendable (String) -> Void)? = nil
    internal var onCoalescedDirectUpsertLoadForTesting: (@Sendable () -> Void)? = nil
    internal var onWaitingForInFlightDeferredKeyFlushForTesting: (@Sendable () -> Void)? = nil

    internal func setOnOriginLockContentionForTesting(_ hook: (@Sendable (String) -> Void)?) {
        onOriginLockContentionForTesting = hook
    }

    internal func setOnCoalescedDirectUpsertLoadForTesting(_ hook: (@Sendable () -> Void)?) {
        onCoalescedDirectUpsertLoadForTesting = hook
    }

    internal func setOnWaitingForInFlightDeferredKeyFlushForTesting(_ hook: (@Sendable () -> Void)?) {
        onWaitingForInFlightDeferredKeyFlushForTesting = hook
    }

    private func noteEndpointsConvergenceStateChanged() {
        endpointsConvergenceSequence &+= 1
    }

    private var hasPendingEndpointsConvergence: Bool {
        !hasLoadedPersistedEndpoints
            || !pendingDeferredKeyOperations.isEmpty
            || inFlightDeferredKeyFlushTask != nil
            || needsPersistAfterEndpointsLoad
            || lastEndpointsPersistenceErrorDescription != nil
            || !pendingOrphanOriginCandidates.isEmpty
            || activeInFlightSaveEndpointsCount > 0
            || activeInFlightOrphanCleanupCount > 0
    }

    private struct ResolutionSnapshotVersion: Equatable {
        let stateVersion: UInt64
        let latestSelectionSequence: UInt64
        let selectionPersistenceVersion: UInt64
        let selectionStateVersion: UInt64
        let endpointMutationVersion: UInt64
        let endpointKeyRevisionVersion: UInt64
        let hasLoadedPersistedEndpoints: Bool
        let hasLoadedPersistedSelection: Bool
        let hasExplicitSelectionMutation: Bool
        let hasPendingEndpointsConvergence: Bool
        let endpointsConvergenceSequence: UInt64
    }

    private struct EndpointOutcomeSnapshot {
        let controllerStateVersion: UInt64
        let selectionStateVersion: UInt64
        let endpoints: [EndpointConfiguration]
        let keyRevisions: [UUID: UInt64]
        let activeOriginKeyRevisions: [UUID: UInt64]
        let lastClearedOrphanOriginSequenceByOrigin: [CanonicalOrigin: UInt64]
        let localities: [UUID: OllamaLocalityStatus]
        let localityObservationSequences: [UUID: UInt64]
        let keychainPersistenceMode: KeychainPersistenceMode
        let keychainModeObservationSequence: UInt64
        let activeResolution: ModelSwitchResolution?
        let hasLoadedPersistedEndpoints: Bool
        let hasLoadedPersistedSelection: Bool
        let hasExplicitSelectionMutation: Bool
        let hasPendingEndpointsConvergence: Bool
        let endpointsConvergenceSequence: UInt64
    }

    public init(
        configurationStore: any ProviderConfigurationStoring = InMemoryProviderConfigurationStore(),
        backendBuilder: any ModelBackendBuilding = DefaultOrchestratorBackendBuilder()
    ) {
        self.configurationStore = configurationStore
        self.backendBuilder = backendBuilder
    }

    public func loadPersistedEndpointsSnapshot(
        activeCustomRuleCount: Int = 0,
        readinessController: SystemReadinessController
    ) async -> PersistedEndpointsSnapshot {
        await ensurePersistedEndpointsLoadedIfNeeded()
        // Concurrent endpoint mutations are finite user actions; yield cooperatively on retry.
        while true {
            let versionBefore = currentResolutionSnapshotVersion()
            let selectionSnapshot = currentSelection
            let isFirstLaunchSnapshot = isFirstLaunchDefault
            let endpointsSnapshot = endpoints
            let keyRevisionsSnapshot = endpointKeyRevisionByID
            let activeOriginKeyRevisionsSnapshot = endpointActiveOriginKeyRevisionByID
            let directInjectedSnapshot = directInjectedBackend
            var (localities, localitySeqs) = await readinessController.classifyOllamaEndpointsWithSequences(in: endpointsSnapshot)
            if currentResolutionSnapshotVersion() != versionBefore {
                await Task.yield()
                continue
            }
            let activeSelectionResolution: ModelSwitchResolution?
            let mode: KeychainPersistenceMode
            let modeSeq: UInt64
            if versionBefore.hasLoadedPersistedEndpoints,
               case .configuredEndpoint = selectionSnapshot {
                let resolved = await buildResolution(
                    for: selectionSnapshot,
                    isFirstLaunchDefault: isFirstLaunchSnapshot,
                    endpointsSnapshot: endpointsSnapshot,
                    keyRevisionsSnapshot: keyRevisionsSnapshot,
                    activeOriginKeyRevisionsSnapshot: activeOriginKeyRevisionsSnapshot,
                    controllerStateVersion: versionBefore.stateVersion,
                    selectionStateVersion: versionBefore.selectionStateVersion,
                    hasLoadedPersistedEndpointsSnapshot: versionBefore.hasLoadedPersistedEndpoints,
                    hasLoadedPersistedSelectionSnapshot: versionBefore.hasLoadedPersistedSelection,
                    hasExplicitSelectionMutationSnapshot: versionBefore.hasExplicitSelectionMutation,
                    hasPendingEndpointsConvergenceSnapshot: versionBefore.hasPendingEndpointsConvergence,
                    endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                    precomputedLocalities: localities,
                    precomputedLocalitySequences: localitySeqs,
                    directInjectedBackendSnapshot: directInjectedSnapshot,
                    activeCustomRuleCount: activeCustomRuleCount,
                    readinessController: readinessController
                )
                activeSelectionResolution = resolved
                localities = resolved.ollamaLocalityStatuses
                localitySeqs = resolved.ollamaLocalityObservationSequences
                mode = resolved.keychainPersistenceMode
                modeSeq = resolved.keychainModeObservationSequence
            } else {
                activeSelectionResolution = nil
                let observed = await observeCurrentKeychainMode()
                mode = observed.mode
                modeSeq = observed.sequence
            }
            if currentResolutionSnapshotVersion() == versionBefore {
                return PersistedEndpointsSnapshot(
                    endpoints: endpointsSnapshot,
                    endpointKeyRevisions: keyRevisionsSnapshot,
                    endpointActiveOriginKeyRevisions: activeOriginKeyRevisionsSnapshot,
                    ollamaLocalityStatuses: localities,
                    keychainPersistenceMode: mode,
                    hasLoadedPersistedEndpoints: versionBefore.hasLoadedPersistedEndpoints,
                    hasPendingEndpointsConvergence: versionBefore.hasPendingEndpointsConvergence,
                    endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                    ollamaLocalityObservationSequences: localitySeqs,
                    keychainModeObservationSequence: modeSeq,
                    activeSelectionResolution: activeSelectionResolution,
                    controllerStateVersion: versionBefore.stateVersion,
                    selection: selectionSnapshot,
                    selectionStateVersion: versionBefore.selectionStateVersion,
                    directInjectedBackendToken: directInjectedSnapshot?.token
                )
            }
            await Task.yield()
        }
    }

    public func currentStateVersion() -> UInt64 {
        stateVersion
    }

    public func resolveCurrentModelStateSnapshot(
        activeCustomRuleCount: Int = 0,
        readinessController: SystemReadinessController,
        coordinatorAdoptedState: CoordinatorAdoptedModelState
    ) async -> ModelStateSyncSnapshot {
        await ensurePersistedConfigurationLoadedIfNeeded()
        let snapshot = await buildConsistentEndpointOutcomeSnapshot(
            targetEndpointID: nil,
            activeCustomRuleCount: activeCustomRuleCount,
            readinessController: readinessController,
            coordinatorSelection: coordinatorAdoptedState.selection,
            coordinatorAdoptedState: coordinatorAdoptedState
        )
        return ModelStateSyncSnapshot(
            controllerStateVersion: snapshot.controllerStateVersion,
            selectionStateVersion: snapshot.selectionStateVersion,
            endpoints: snapshot.endpoints,
            endpointKeyRevisions: snapshot.keyRevisions,
            endpointActiveOriginKeyRevisions: snapshot.activeOriginKeyRevisions,
            ollamaLocalityStatuses: snapshot.localities,
            keychainPersistenceMode: snapshot.keychainPersistenceMode,
            activeSelectionResolution: snapshot.activeResolution,
            hasLoadedPersistedEndpoints: snapshot.hasLoadedPersistedEndpoints,
            hasLoadedPersistedSelection: snapshot.hasLoadedPersistedSelection,
            hasExplicitSelectionMutation: snapshot.hasExplicitSelectionMutation,
            hasPendingEndpointsConvergence: snapshot.hasPendingEndpointsConvergence,
            endpointsConvergenceSequence: snapshot.endpointsConvergenceSequence,
            ollamaLocalityObservationSequences: snapshot.localityObservationSequences,
            keychainModeObservationSequence: snapshot.keychainModeObservationSequence
        )
    }

    // MARK: - First-Launch Default vs Persisted Selection Restoration

    /// Restores endpoints and the saved model selection from `ProviderConfigurationStoring`.
    /// When `loadSavedSelection()` returns `nil` (first launch), defaults strictly to `.appleFoundationModels`
    /// without persisting an implicit preference and never auto-selects `LM Studio` or any external endpoint.
    public func restoreInitialSelection(
        activeCustomRuleCount: Int = 0,
        readinessController: SystemReadinessController
    ) async -> ModelSwitchResolution {
        await ensurePersistedConfigurationLoadedIfNeeded()

        return await buildConsistentResolution(
            activeCustomRuleCount: activeCustomRuleCount,
            readinessController: readinessController,
            probeAbortToken: .never
        )
    }

    // MARK: - Explicit User Model Selection

    /// Persists an explicit user model choice, builds its `ModelBackend` fail-closed (zero silent fallback),
    /// and computes the updated 4-field `ProvenanceBadge` **before** any subsequent turn can run.
    public func selectModel(
        _ selection: SavedModelSelection,
        activeCustomRuleCount: Int = 0,
        readinessController: SystemReadinessController,
        operationSequence: UInt64? = nil,
        probeAbortToken: AbortToken = .never
    ) async -> ModelSwitchResolution {
        await ensurePersistedConfigurationLoadedIfNeeded()

        if let seq = operationSequence, seq < latestSelectionSequence {
            return await buildConsistentResolution(
                activeCustomRuleCount: activeCustomRuleCount,
                readinessController: readinessController,
                probeAbortToken: probeAbortToken
            )
        }
        if let seq = operationSequence {
            latestSelectionSequence = max(latestSelectionSequence, seq)
        }

        self.hasExplicitSelectionMutation = true
        self.isFirstLaunchDefault = false
        self.currentSelection = selection
        self.directInjectedBackend = nil
        self.lastSelectionLoadErrorDescription = nil
        self.hasLoadedPersistedSelection = true
        self.hasLoadedPersistedConfiguration = self.hasLoadedPersistedEndpoints && self.hasLoadedPersistedSelection
        self.selectionStateVersion &+= 1
        self.stateVersion &+= 1
        self.latestExplicitlyPersistedSelection = selection
        self.selectionPersistenceVersion &+= 1

        var persistedVersion = self.selectionPersistenceVersion
        while true {
            let toPersist = self.latestExplicitlyPersistedSelection ?? self.currentSelection
            do {
                try await configurationStore.saveSelection(toPersist)
                self.lastSelectionPersistenceErrorDescription = nil
            } catch {
                self.lastSelectionPersistenceErrorDescription = error.localizedDescription
            }
            if self.selectionPersistenceVersion == persistedVersion {
                break
            }
            persistedVersion = self.selectionPersistenceVersion
        }

        return await buildConsistentResolution(
            activeCustomRuleCount: activeCustomRuleCount,
            readinessController: readinessController,
            probeAbortToken: probeAbortToken
        )
    }

    /// Synchronizes selection metadata when `SessionCoordinator.setModelBackend(_:)` is called directly.
    @discardableResult
    public func recordDirectBackendInjection(
        _ backend: any ModelBackend,
        readinessController: SystemReadinessController? = nil,
        operationSequence: UInt64? = nil
    ) async -> DirectBackendInjectionSnapshot {
        await ensurePersistedEndpointsLoadedIfNeeded()
        if let seq = operationSequence, seq < latestSelectionSequence {
            if let readinessController {
                // Concurrent endpoint/selection mutations are finite user actions; yield cooperatively on retry.
                while true {
                    let versionBefore = currentResolutionSnapshotVersion()
                    let endpointsSnapshot = endpoints
                    let keyRevisionsSnapshot = endpointKeyRevisionByID
                    let activeOriginKeyRevisionsSnapshot = endpointActiveOriginKeyRevisionByID
                    let tokenSnapshot = directInjectedBackend?.token
                    let (localities, localitySeqs) = await readinessController.classifyOllamaEndpointsWithSequences(in: endpointsSnapshot)
                    let (mode, modeSeq) = await observeCurrentKeychainMode()
                    if currentResolutionSnapshotVersion() == versionBefore {
                        return DirectBackendInjectionSnapshot(
                            applied: false,
                            controllerStateVersion: versionBefore.stateVersion,
                            selectionStateVersion: versionBefore.selectionStateVersion,
                            endpoints: endpointsSnapshot,
                            endpointKeyRevisions: keyRevisionsSnapshot,
                            endpointActiveOriginKeyRevisions: activeOriginKeyRevisionsSnapshot,
                            directInjectedBackendToken: tokenSnapshot,
                            ollamaLocalityStatuses: localities,
                            keychainPersistenceMode: mode,
                            hasLoadedPersistedEndpoints: versionBefore.hasLoadedPersistedEndpoints,
                            hasPendingEndpointsConvergence: versionBefore.hasPendingEndpointsConvergence,
                            endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                            ollamaLocalityObservationSequences: localitySeqs,
                            keychainModeObservationSequence: modeSeq
                        )
                    }
                    await Task.yield()
                }
            }
            // Concurrent endpoint/selection mutations are finite user actions; yield cooperatively on retry.
            while true {
                let versionBefore = currentResolutionSnapshotVersion()
                let endpointsSnapshot = endpoints
                let keyRevisionsSnapshot = endpointKeyRevisionByID
                let activeOriginKeyRevisionsSnapshot = endpointActiveOriginKeyRevisionByID
                let tokenSnapshot = directInjectedBackend?.token
                let (mode, modeSeq) = await observeCurrentKeychainMode()
                if currentResolutionSnapshotVersion() == versionBefore {
                    return DirectBackendInjectionSnapshot(
                        applied: false,
                        controllerStateVersion: versionBefore.stateVersion,
                        selectionStateVersion: versionBefore.selectionStateVersion,
                        endpoints: endpointsSnapshot,
                        endpointKeyRevisions: keyRevisionsSnapshot,
                        endpointActiveOriginKeyRevisions: activeOriginKeyRevisionsSnapshot,
                        directInjectedBackendToken: tokenSnapshot,
                        ollamaLocalityStatuses: nil,
                        keychainPersistenceMode: mode,
                        hasLoadedPersistedEndpoints: versionBefore.hasLoadedPersistedEndpoints,
                        hasPendingEndpointsConvergence: versionBefore.hasPendingEndpointsConvergence,
                        endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                        ollamaLocalityObservationSequences: [:],
                        keychainModeObservationSequence: modeSeq
                    )
                }
                await Task.yield()
            }
        }
        if let seq = operationSequence {
            latestSelectionSequence = max(latestSelectionSequence, seq)
        }
        self.hasExplicitSelectionMutation = true
        self.lastSelectionLoadErrorDescription = nil
        self.hasLoadedPersistedSelection = true
        self.hasLoadedPersistedConfiguration = self.hasLoadedPersistedEndpoints && self.hasLoadedPersistedSelection
        self.isFirstLaunchDefault = false
        self.currentSelection = Self.selection(matching: backend.id)
        let token = UUID()
        let injectedOrder = allocateInternalOriginKeyOrder()
        self.directInjectedBackend = (token: token, backend: backend, injectedAtKeyOrder: injectedOrder)
        self.selectionStateVersion &+= 1
        self.stateVersion &+= 1
        if let readinessController {
            // Concurrent endpoint/selection mutations are finite user actions; yield cooperatively on retry.
            while true {
                let versionBefore = currentResolutionSnapshotVersion()
                let endpointsSnapshot = endpoints
                let keyRevisionsSnapshot = endpointKeyRevisionByID
                let activeOriginKeyRevisionsSnapshot = endpointActiveOriginKeyRevisionByID
                let tokenSnapshot = directInjectedBackend?.token
                let (localities, localitySeqs) = await readinessController.classifyOllamaEndpointsWithSequences(in: endpointsSnapshot)
                let (mode, modeSeq) = await observeCurrentKeychainMode()
                if currentResolutionSnapshotVersion() == versionBefore {
                    return DirectBackendInjectionSnapshot(
                        applied: tokenSnapshot == token,
                        controllerStateVersion: versionBefore.stateVersion,
                        selectionStateVersion: versionBefore.selectionStateVersion,
                        endpoints: endpointsSnapshot,
                        endpointKeyRevisions: keyRevisionsSnapshot,
                        endpointActiveOriginKeyRevisions: activeOriginKeyRevisionsSnapshot,
                        directInjectedBackendToken: tokenSnapshot,
                        ollamaLocalityStatuses: localities,
                        keychainPersistenceMode: mode,
                        hasLoadedPersistedEndpoints: versionBefore.hasLoadedPersistedEndpoints,
                        hasPendingEndpointsConvergence: versionBefore.hasPendingEndpointsConvergence,
                        endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                        ollamaLocalityObservationSequences: localitySeqs,
                        keychainModeObservationSequence: modeSeq
                    )
                }
                await Task.yield()
            }
        }
        // Concurrent endpoint/selection mutations are finite user actions; yield cooperatively on retry.
        while true {
            let versionBefore = currentResolutionSnapshotVersion()
            let endpointsSnapshot = endpoints
            let keyRevisionsSnapshot = endpointKeyRevisionByID
            let activeOriginKeyRevisionsSnapshot = endpointActiveOriginKeyRevisionByID
            let tokenSnapshot = directInjectedBackend?.token
            let (mode, modeSeq) = await observeCurrentKeychainMode()
            if currentResolutionSnapshotVersion() == versionBefore {
                return DirectBackendInjectionSnapshot(
                    applied: tokenSnapshot == token,
                    controllerStateVersion: versionBefore.stateVersion,
                    selectionStateVersion: versionBefore.selectionStateVersion,
                    endpoints: endpointsSnapshot,
                    endpointKeyRevisions: keyRevisionsSnapshot,
                    endpointActiveOriginKeyRevisions: activeOriginKeyRevisionsSnapshot,
                    directInjectedBackendToken: tokenSnapshot,
                    ollamaLocalityStatuses: nil,
                    keychainPersistenceMode: mode,
                    hasLoadedPersistedEndpoints: versionBefore.hasLoadedPersistedEndpoints,
                    hasPendingEndpointsConvergence: versionBefore.hasPendingEndpointsConvergence,
                    endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                    ollamaLocalityObservationSequences: [:],
                    keychainModeObservationSequence: modeSeq
                )
            }
            await Task.yield()
        }
    }

    // MARK: - Endpoint Upsert, Origin-Edit Key Hygiene & External-Route Acknowledgement

    public static func validateModelIdentifierErrorDescription(_ modelIdentifier: String) -> String? {
        ProviderConfigurationStore.validateModelIdentifier(modelIdentifier)?.localizedDescription
    }

    public static func validateEndpointConfigurationErrorDescription(_ configuration: EndpointConfiguration) -> String? {
        ProviderConfigurationStore.validateEndpointConfiguration(configuration)?.localizedDescription
    }

    public static func credentialsRejectedErrorForTesting(_ message: String) -> any Error {
        ProviderConfigurationStoreError.credentialsProhibitedInConfiguration(message)
    }

    private func sanitizeUpsertedEndpoint(
        _ config: EndpointConfiguration,
        against previous: EndpointConfiguration?,
        operationSequence: UInt64?
    ) -> EndpointConfiguration {
        var normalized = config
        if normalized.preset == .ollama {
            if let previous {
                let routeOrPresetChanged = OllamaRouteDescriptor(endpoint: previous)
                    != OllamaRouteDescriptor(endpoint: normalized)
                if routeOrPresetChanged || !previous.externalRouteAcknowledged {
                    normalized.externalRouteAcknowledged = false
                }
            } else {
                normalized.externalRouteAcknowledged = false
            }
        } else if let previous,
                  (previous.modelIdentifier != config.modelIdentifier
                      || previous.canonicalOrigin != config.canonicalOrigin
                      || previous.baseURLString != config.baseURLString
                      || previous.apiStyle != config.apiStyle
                      || previous.modelSpeedTier != config.modelSpeedTier
                      || previous.vertexProjectID != config.vertexProjectID
                      || previous.vertexLocation != config.vertexLocation
                      || previous.openCodeProviderID != config.openCodeProviderID),
                  previous.externalRouteAcknowledged && config.externalRouteAcknowledged {
            // Prevent a changed model tag (e.g. switching to a `-cloud` tag) or changed host from inheriting
            // a stale external-route acknowledgement.
            normalized.externalRouteAcknowledged = false
        }

        // R32-B4: preserve newer per-field mutations (capability overrides and same-route external ack)
        // when an older full upsert resumes after they already committed.
        if let seq = operationSequence, let previous {
            if let latestVision = latestVisionOverrideSequenceByID[config.id], seq < latestVision {
                normalized.visionOverride = previous.visionOverride
            }
            if let latestJSON = latestStructuredJSONOverrideSequenceByID[config.id], seq < latestJSON {
                normalized.structuredJSONOverride = previous.structuredJSONOverride
            }
            let sameRoute = OllamaRouteDescriptor(endpoint: previous)
                == OllamaRouteDescriptor(endpoint: normalized)
                && previous.modelSpeedTier == normalized.modelSpeedTier
                && previous.vertexProjectID == normalized.vertexProjectID
                && previous.vertexLocation == normalized.vertexLocation
                && previous.openCodeProviderID == normalized.openCodeProviderID
            if sameRoute,
               let latestAck = latestAckSequenceByID[config.id],
               seq < latestAck,
               previous.externalRouteAcknowledged {
                normalized.externalRouteAcknowledged = true
            }
        }
        return normalized
    }

    public func upsertEndpointConfiguration(
        _ config: EndpointConfiguration,
        apiKey: String?,
        insertOnlyIfAbsent: Bool = false,
        activeCustomRuleCount: Int = 0,
        readinessController: SystemReadinessController,
        coordinatorSelection: SavedModelSelection? = nil,
        operationSequence: UInt64? = nil,
        coordinatorAdoptedState: CoordinatorAdoptedModelState? = nil
    ) async -> EndpointUpsertOutcome {
        await ensurePersistedConfigurationLoadedIfNeeded(coalesceInFlightEndpointsLoad: false)

        // Lock DAG (deadlock-free): Level 1 endpoint lock -> Level 2 sorted canonical-origin locks.
        // Locks are never held across saveEndpoints/saveSelection.
        let mutationResult: (
            staleRejected: Bool,
            didMutateState: Bool,
            normalized: EndpointConfiguration,
            unsharedOrphanOrigins: Set<CanonicalOrigin>,
            clearSeqBeforeMutation: UInt64
        ) = await withEndpointMutationLock(for: config.id) {
            if insertOnlyIfAbsent, let existing = endpoints.first(where: { $0.id == config.id }) {
                return (true, false, existing, [], orphanClearSequence)
            }
            if let seq = operationSequence,
               let latest = latestEndpointOperationSequenceByID[config.id],
               seq < latest {
                let current = endpoints.first(where: { $0.id == config.id }) ?? config
                if apiKey != nil, (!config.preset.usesStoredAPIKey || !current.preset.usesStoredAPIKey) {
                    recordKeychainError(
                        originKey: "runtime:\(config.preset.rawValue):\(config.id.uuidString.lowercased())",
                        kind: .directMutation,
                        operationID: UUID(),
                        operationSequence: seq,
                        internalOrder: allocateInternalOriginKeyOrder(),
                        message: "Keychain API key mutations are prohibited for this runtime preset."
                    )
                    return (true, false, current, [], orphanClearSequence)
                }
                guard let apiKey,
                      !insertOnlyIfAbsent,
                      config.preset.usesStoredAPIKey,
                      let currentEndpoint = endpoints.first(where: { $0.id == config.id }),
                      currentEndpoint.preset.usesStoredAPIKey,
                      let currentOrigin = currentEndpoint.canonicalOrigin,
                      currentOrigin == config.canonicalOrigin else {
                    return (true, false, current, [], orphanClearSequence)
                }
                if let err = ProviderConfigurationStore.validateEndpointConfiguration(config)
                    ?? ProviderConfigurationStore.validateEndpointConfiguration(current) {
                    self.lastEndpointsPersistenceErrorDescription = err.localizedDescription
                    noteEndpointsConvergenceStateChanged()
                    return (true, false, current, [], orphanClearSequence)
                }
                return await withOriginMutationLocks(for: [currentOrigin]) {
                    guard let lockedCurrent = endpoints.first(where: { $0.id == config.id }),
                          lockedCurrent.preset.usesStoredAPIKey,
                          lockedCurrent.canonicalOrigin == config.canonicalOrigin,
                          let storageURL = Self.originStorageURL(for: lockedCurrent) else {
                        return (true, false, endpoints.first(where: { $0.id == config.id }) ?? config, [], orphanClearSequence)
                    }
                    let targetOriginKey = lockedCurrent.canonicalOrigin?.originString ?? storageURL.absoluteString
                    if let maxObservedSeq = maxObservedExplicitSequenceByOrigin[targetOriginKey],
                       seq < maxObservedSeq {
                        return (true, false, lockedCurrent, [], orphanClearSequence)
                    }
                    let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let keyOrder = allocateInternalOriginKeyOrder()
                    if !hasLoadedPersistedEndpoints {
                        pendingUnloadedEndpointOperations.append(
                            .deferredKeyOperation(
                                PendingDeferredKeyOperation(
                                    endpointID: lockedCurrent.id,
                                    canonicalOrigin: currentOrigin,
                                    storageURL: storageURL,
                                    trimmedAPIKey: trimmedKey,
                                    operationSequence: seq,
                                    internalOrder: keyOrder,
                                    allowClearWhenShared: false
                                )
                            )
                        )
                        return (false, false, lockedCurrent, [], orphanClearSequence)
                    }
                    let prevSnapshot = await capturePreviousKeySnapshot(for: storageURL)
                    guard let preWrite = endpoints.first(where: { $0.id == config.id }),
                          preWrite.preset.usesStoredAPIKey,
                          preWrite.canonicalOrigin == currentOrigin else {
                        return (true, false, endpoints.first(where: { $0.id == config.id }) ?? config, [], orphanClearSequence)
                    }
                    do {
                        if trimmedKey.isEmpty {
                            try await backendBuilder.clearAPIKey(for: storageURL)
                        } else {
                            let storeSeq = allocateKeychainModeSequence()
                            let updatedMode = try await backendBuilder.storeAPIKey(trimmedKey, for: storageURL)
                            _ = recordObservedKeychainMode(updatedMode, sequence: storeSeq)
                        }
                        guard let postWrite = endpoints.first(where: { $0.id == config.id }),
                              postWrite.preset.usesStoredAPIKey,
                              postWrite.canonicalOrigin == currentOrigin else {
                            if let prevSnapshot {
                                await applySingleKeychainRollback(
                                    originKey: targetOriginKey, storageURL: storageURL,
                                    previousKey: prevSnapshot, operationSequence: seq, internalOrder: keyOrder
                                )
                            }
                            return (true, false, endpoints.first(where: { $0.id == config.id }) ?? config, [], orphanClearSequence)
                        }
                        if let prevSnapshot {
                            pendingKeychainRollbacks.append(PendingKeychainRollback(
                                originKey: targetOriginKey, origin: currentOrigin, storageURL: storageURL,
                                previousKey: prevSnapshot, mutationVersion: endpointMutationVersion,
                                operationSequence: seq, internalOrder: keyOrder
                            ))
                        }
                        recordOriginKeyOrder(
                            originKey: targetOriginKey,
                            operationSequence: seq,
                            internalOrder: keyOrder
                        )
                        resolveDirectMutationAndOrphanKeychainErrors(
                            originKey: targetOriginKey,
                            operationSequence: seq,
                            internalOrder: keyOrder
                        )
                        pruneNonExecutablePendingDeferredKeyOperations()
                    } catch {
                        recordKeychainError(
                            originKey: targetOriginKey,
                            kind: .directMutation,
                            operationID: UUID(),
                            operationSequence: seq,
                            internalOrder: keyOrder,
                            message: error.localizedDescription
                        )
                        return (true, false, lockedCurrent, [], orphanClearSequence)
                    }
                    recordEndpointKeyRevisionsAndInvalidateInjectedBackend(
                        directlyAffectedEndpointIDs: [lockedCurrent.id],
                        affectedOrigins: [currentOrigin],
                        commitKeyOrder: allocateInternalOriginKeyOrder()
                    )
                    stateVersion &+= 1
                    return (false, true, lockedCurrent, [], orphanClearSequence)
                }
            }

            let initialPrevious = endpoints.first(where: { $0.id == config.id })
            let originsToLock = [initialPrevious?.canonicalOrigin, config.canonicalOrigin].compactMap { $0 }

            return await withOriginMutationLocks(for: originsToLock) {
                let clearSeqBeforeMutation = orphanClearSequence
                let wasLoadedBeforeKeychainIO = hasLoadedPersistedEndpoints
                let previous = endpoints.first(where: { $0.id == config.id })
                if insertOnlyIfAbsent, let existing = previous {
                    return (true, false, existing, [], clearSeqBeforeMutation)
                }
                if apiKey != nil, (!config.preset.usesStoredAPIKey || previous?.preset.usesStoredAPIKey == false) {
                    recordKeychainError(
                        originKey: "runtime:\(config.preset.rawValue):\(config.id.uuidString.lowercased())",
                        kind: .directMutation,
                        operationID: UUID(),
                        operationSequence: operationSequence,
                        internalOrder: allocateInternalOriginKeyOrder(),
                        message: "Keychain API key mutations are prohibited for this runtime preset."
                    )
                    return (true, false, previous ?? config, [], clearSeqBeforeMutation)
                }
                var normalized = sanitizeUpsertedEndpoint(
                    config,
                    against: previous,
                    operationSequence: operationSequence
                )
                if let validationError = ProviderConfigurationStore.validateEndpointConfiguration(normalized) {
                    self.lastEndpointsPersistenceErrorDescription = validationError.localizedDescription
                    noteEndpointsConvergenceStateChanged()
                    return (true, false, previous ?? normalized, [], clearSeqBeforeMutation)
                }

                var didModifyAnyKey = false
                var capturedRollback: (originKey: String, origin: CanonicalOrigin, storageURL: URL, previousKey: PreviousKeySnapshot, operationSequence: UInt64?, internalOrder: UInt64)? = nil
                var deferredInsertKeyOrder: UInt64? = nil
                var deferredKeyOperation: PendingDeferredKeyOperation? = nil
                var touchedOrigins: Set<CanonicalOrigin> = []

                let shouldDeferInsertOnlyKeychainMutation = insertOnlyIfAbsent && !hasLoadedPersistedEndpoints
                if let apiKey {
                    if shouldDeferInsertOnlyKeychainMutation {
                        deferredInsertKeyOrder = allocateInternalOriginKeyOrder()
                    } else {
                        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        let hasPendingSameOriginUnloadedKeyOp = normalized.canonicalOrigin.map {
                            hasPendingUnloadedKeyOperation(for: $0)
                        } ?? false
                        if !hasLoadedPersistedEndpoints && (trimmedKey.isEmpty || hasPendingSameOriginUnloadedKeyOp) {
                            if let storageURL = Self.originStorageURL(for: normalized),
                               let origin = normalized.canonicalOrigin {
                                let targetOriginKey = origin.originString
                                let supersededTargetKeyOp: Bool
                                if let seq = operationSequence,
                                   let maxObservedSeq = maxObservedExplicitSequenceByOrigin[targetOriginKey],
                                   seq < maxObservedSeq {
                                    supersededTargetKeyOp = true
                                } else {
                                    supersededTargetKeyOp = false
                                }
                                if !supersededTargetKeyOp {
                                    let keyOrder = allocateInternalOriginKeyOrder()
                                    deferredKeyOperation = PendingDeferredKeyOperation(
                                        endpointID: normalized.id,
                                        canonicalOrigin: origin,
                                        storageURL: storageURL,
                                        trimmedAPIKey: trimmedKey,
                                        operationSequence: operationSequence,
                                        internalOrder: keyOrder,
                                        allowClearWhenShared: false
                                    )
                                }
                            }
                        } else {
                            let isNewOrOriginMove = (previous == nil || previous?.preset.usesStoredAPIKey != true || previous?.canonicalOrigin != normalized.canonicalOrigin)
                            let skipClearForProtectedDestinationOrigin = trimmedKey.isEmpty
                                && isNewOrOriginMove
                                && endpoints.contains { $0.id != normalized.id && $0.preset.usesStoredAPIKey && $0.canonicalOrigin == normalized.canonicalOrigin }
                            if !skipClearForProtectedDestinationOrigin,
                               let storageURL = Self.originStorageURL(for: normalized) {
                                let targetOriginKey = normalized.canonicalOrigin?.originString ?? storageURL.absoluteString
                                let supersededTargetKeyOp: Bool
                                if let seq = operationSequence,
                                   let maxObservedSeq = maxObservedExplicitSequenceByOrigin[targetOriginKey],
                                   seq < maxObservedSeq {
                                    supersededTargetKeyOp = true
                                } else {
                                    supersededTargetKeyOp = false
                                }
                                if !supersededTargetKeyOp {
                                    let keyOrder = allocateInternalOriginKeyOrder()
                                    let prevSnapshot = await capturePreviousKeySnapshot(for: storageURL)
                                    do {
                                        if trimmedKey.isEmpty {
                                            try await backendBuilder.clearAPIKey(for: storageURL)
                                        } else {
                                            let storeSeq = allocateKeychainModeSequence()
                                            let updatedMode = try await backendBuilder.storeAPIKey(trimmedKey, for: storageURL)
                                            _ = recordObservedKeychainMode(updatedMode, sequence: storeSeq)
                                        }
                                        recordOriginKeyOrder(
                                            originKey: targetOriginKey,
                                            operationSequence: operationSequence,
                                            internalOrder: keyOrder
                                        )
                                        resolveDirectMutationAndOrphanKeychainErrors(
                                            originKey: targetOriginKey,
                                            operationSequence: operationSequence,
                                            internalOrder: keyOrder
                                        )
                                        didModifyAnyKey = true
                                        if let prevSnapshot, let normalizedOrigin = normalized.canonicalOrigin {
                                            capturedRollback = (originKey: targetOriginKey, origin: normalizedOrigin, storageURL: storageURL, previousKey: prevSnapshot, operationSequence: operationSequence, internalOrder: keyOrder)
                                        }
                                        if let normalizedOrigin = normalized.canonicalOrigin {
                                            touchedOrigins.insert(normalizedOrigin)
                                        }
                                        pruneNonExecutablePendingDeferredKeyOperations()
                                    } catch {
                                        recordKeychainError(
                                            originKey: targetOriginKey,
                                            kind: .directMutation,
                                            operationID: UUID(),
                                            operationSequence: operationSequence,
                                            internalOrder: keyOrder,
                                            message: error.localizedDescription
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                // R36-B3: re-read current endpoint state after suspending on keychain I/O in case a
                // concurrent recovery merged persisted endpoints while storeAPIKey/clearAPIKey was in flight.
                let currentBeforeWrite = endpoints.first(where: { $0.id == normalized.id })
                if insertOnlyIfAbsent, let existingAfterAwait = currentBeforeWrite {
                    if didModifyAnyKey, let rb = capturedRollback {
                        await applySingleKeychainRollback(
                            originKey: rb.originKey, storageURL: rb.storageURL,
                            previousKey: rb.previousKey, operationSequence: rb.operationSequence, internalOrder: rb.internalOrder
                        )
                    }
                    return (true, false, existingAfterAwait, [], clearSeqBeforeMutation)
                }
                if currentBeforeWrite != previous {
                    normalized = sanitizeUpsertedEndpoint(
                        config,
                        against: currentBeforeWrite,
                        operationSequence: operationSequence
                    )
                    if let validationError = ProviderConfigurationStore.validateEndpointConfiguration(normalized) {
                        if didModifyAnyKey, let rb = capturedRollback {
                            await applySingleKeychainRollback(
                                originKey: rb.originKey, storageURL: rb.storageURL,
                                previousKey: rb.previousKey, operationSequence: rb.operationSequence, internalOrder: rb.internalOrder
                            )
                        }
                        self.lastEndpointsPersistenceErrorDescription = validationError.localizedDescription
                        noteEndpointsConvergenceStateChanged()
                        return (true, false, currentBeforeWrite ?? normalized, [], clearSeqBeforeMutation)
                    }
                }

                var unsharedOrphanOrigins: Set<CanonicalOrigin> = []
                var displacedOrigins: Set<CanonicalOrigin> = []
                if wasLoadedBeforeKeychainIO,
                   previous?.preset.usesStoredAPIKey == true,
                   let prevOrigin = previous?.canonicalOrigin,
                   (!normalized.preset.usesStoredAPIKey || prevOrigin != normalized.canonicalOrigin) {
                    displacedOrigins.insert(prevOrigin)
                }
                if currentBeforeWrite?.preset.usesStoredAPIKey == true,
                   let currentOrigin = currentBeforeWrite?.canonicalOrigin,
                   (!normalized.preset.usesStoredAPIKey || currentOrigin != normalized.canonicalOrigin) {
                    displacedOrigins.insert(currentOrigin)
                }
                if !normalized.preset.usesStoredAPIKey {
                    pendingDeferredKeyOperations.removeAll { $0.endpointID == normalized.id }
                }
                for candidate in displacedOrigins {
                    if hasLoadedPersistedEndpoints {
                        let sharedWithAnotherEndpoint = endpoints.contains { other in
                            other.id != normalized.id && other.preset.usesStoredAPIKey && other.canonicalOrigin == candidate
                        }
                        if !sharedWithAnotherEndpoint {
                            pendingOrphanOriginCandidates.insert(candidate)
                            pendingOrphanAffectedEndpointIDsByOrigin[candidate, default: []].insert(normalized.id)
                            unsharedOrphanOrigins.insert(candidate)
                            noteEndpointsConvergenceStateChanged()
                        }
                    }
                }

                if let seq = operationSequence {
                    latestEndpointOperationSequenceByID[config.id] = max(latestEndpointOperationSequenceByID[config.id] ?? 0, seq)
                    latestVisionOverrideSequenceByID[config.id] = max(latestVisionOverrideSequenceByID[config.id] ?? 0, seq)
                    latestStructuredJSONOverrideSequenceByID[config.id] = max(latestStructuredJSONOverrideSequenceByID[config.id] ?? 0, seq)
                    latestAckSequenceByID[config.id] = max(latestAckSequenceByID[config.id] ?? 0, seq)
                }

                let didMutateState = (previous != normalized) || (currentBeforeWrite != normalized) || didModifyAnyKey
                if !hasLoadedPersistedEndpoints && !insertOnlyIfAbsent {
                    pendingUnloadedEndpointOperations.append(
                        .fullUpsert(
                            normalized,
                            deferredKeyOperation: deferredKeyOperation
                        )
                    )
                }
                if didMutateState {
                    if !hasLoadedPersistedEndpoints && insertOnlyIfAbsent {
                        pendingUnloadedEndpointOperations.append(
                            .insertOnlyIfAbsent(
                                normalized,
                                deferredAPIKey: apiKey,
                                operationSequence: operationSequence,
                                internalOrder: deferredInsertKeyOrder
                            )
                        )
                    }
                    if let freshIndex = endpoints.firstIndex(where: { $0.id == normalized.id }) {
                        endpoints[freshIndex] = normalized
                    } else {
                        endpoints.append(normalized)
                    }
                    if let injected = self.directInjectedBackend,
                       let injectedEndpointID = injected.backend.id.configuredEndpointID,
                       injectedEndpointID == normalized.id {
                        self.directInjectedBackend = nil
                    }
                    mutatedEndpointIDs.insert(normalized.id)
                    endpointMutationVersion &+= 1
                    if didModifyAnyKey, let rb = capturedRollback {
                        pendingKeychainRollbacks.append(PendingKeychainRollback(
                            originKey: rb.originKey, origin: rb.origin, storageURL: rb.storageURL,
                            previousKey: rb.previousKey, mutationVersion: endpointMutationVersion,
                            operationSequence: rb.operationSequence, internalOrder: rb.internalOrder
                        ))
                    }
                    stateVersion &+= 1
                    handleEndpointsCollectionMutated()
                }

                if didModifyAnyKey {
                    recordEndpointKeyRevisionsAndInvalidateInjectedBackend(
                        directlyAffectedEndpointIDs: [normalized.id],
                        affectedOrigins: touchedOrigins,
                        commitKeyOrder: allocateInternalOriginKeyOrder()
                    )
                }

                return (false, didMutateState, normalized, unsharedOrphanOrigins, clearSeqBeforeMutation)
            }
        }

        if !mutationResult.staleRejected
            && (mutationResult.didMutateState
                || lastEndpointsPersistenceErrorDescription != nil
                || needsPersistAfterEndpointsLoad) {
            await persistEndpointsUntilConverged()
        }

        let clearedOrigins: Set<CanonicalOrigin>
        if !mutationResult.staleRejected
            && pendingDeferredKeyOperations.isEmpty
            && inFlightDeferredKeyFlushTask == nil {
            var affectedByOrigin: [CanonicalOrigin: Set<UUID>] = [:]
            for origin in mutationResult.unsharedOrphanOrigins {
                affectedByOrigin[origin, default: []].insert(mutationResult.normalized.id)
            }
            clearedOrigins = await flushPendingOrphanOriginCleanupIfPersisted(
                additionalAffectedEndpointIDsByOrigin: affectedByOrigin
            )
        } else {
            clearedOrigins = []
        }

        let snapshot = await buildConsistentEndpointOutcomeSnapshot(
            targetEndpointID: mutationResult.didMutateState ? mutationResult.normalized.id : nil,
            activeCustomRuleCount: activeCustomRuleCount,
            readinessController: readinessController,
            coordinatorSelection: coordinatorSelection,
            coordinatorAdoptedState: coordinatorAdoptedState
        )
        let didClearPreviousOriginKey = mutationResult.unsharedOrphanOrigins.contains { origin in
            clearedOrigins.contains(origin)
                || (snapshot.lastClearedOrphanOriginSequenceByOrigin[origin] ?? 0) > mutationResult.clearSeqBeforeMutation
        }

        return EndpointUpsertOutcome(
            endpoints: snapshot.endpoints,
            updatedConfiguration: mutationResult.normalized,
            didClearPreviousOriginKey: didClearPreviousOriginKey,
            keychainPersistenceMode: snapshot.keychainPersistenceMode,
            ollamaLocalityStatuses: snapshot.localities,
            activeSelectionResolution: snapshot.activeResolution,
            endpointKeyRevisions: snapshot.keyRevisions,
            endpointActiveOriginKeyRevisions: snapshot.activeOriginKeyRevisions,
            controllerStateVersion: snapshot.controllerStateVersion,
            selectionStateVersion: snapshot.selectionStateVersion,
            hasLoadedPersistedEndpoints: snapshot.hasLoadedPersistedEndpoints,
            hasPendingEndpointsConvergence: snapshot.hasPendingEndpointsConvergence,
            endpointsConvergenceSequence: snapshot.endpointsConvergenceSequence,
            ollamaLocalityObservationSequences: snapshot.localityObservationSequences,
            keychainModeObservationSequence: snapshot.keychainModeObservationSequence
        )
    }

    public func updateEndpointCapabilityOverrides(
        for endpointID: UUID,
        fallbackConfiguration: EndpointConfiguration,
        visionOverride: Bool? = nil,
        structuredJSONOverride: Bool? = nil,
        activeCustomRuleCount: Int = 0,
        readinessController: SystemReadinessController,
        coordinatorSelection: SavedModelSelection? = nil,
        operationSequence: UInt64? = nil,
        coordinatorAdoptedState: CoordinatorAdoptedModelState? = nil
    ) async -> EndpointUpsertOutcome {
        await ensurePersistedConfigurationLoadedIfNeeded()

        let mutationResult: (
            staleRejected: Bool,
            didMutateState: Bool,
            normalized: EndpointConfiguration
        ) = await withEndpointMutationLock(for: endpointID) {
            let baseSeq = latestEndpointOperationSequenceByID[endpointID] ?? 0
            let applyVision = (visionOverride != nil) && !(
                operationSequence != nil
                    && operationSequence! < max(baseSeq, latestVisionOverrideSequenceByID[endpointID] ?? 0)
            )
            let applyJSON = (structuredJSONOverride != nil) && !(
                operationSequence != nil
                    && operationSequence! < max(baseSeq, latestStructuredJSONOverrideSequenceByID[endpointID] ?? 0)
            )
            let requestedAnyOverride = (visionOverride != nil || structuredJSONOverride != nil)
            if requestedAnyOverride {
                if !applyVision && !applyJSON {
                    let current = endpoints.first(where: { $0.id == endpointID }) ?? fallbackConfiguration
                    return (true, false, current)
                }
            } else if let seq = operationSequence, seq < baseSeq {
                let current = endpoints.first(where: { $0.id == endpointID }) ?? fallbackConfiguration
                return (true, false, current)
            }

            let initialExisting = endpoints.first(where: { $0.id == endpointID })
            let originsToLock: [CanonicalOrigin] = (initialExisting == nil)
                ? [fallbackConfiguration.canonicalOrigin].compactMap { $0 }
                : []

            return await withOriginMutationLocks(for: originsToLock) {
                let existing = endpoints.first(where: { $0.id == endpointID })
                var normalized: EndpointConfiguration
                if let existing {
                    normalized = existing
                } else {
                    normalized = fallbackConfiguration
                    normalized.id = endpointID
                    if normalized.preset == .ollama {
                        normalized.externalRouteAcknowledged = false
                    }
                }
                if applyVision, let visionOverride {
                    normalized.visionOverride = visionOverride
                }
                if applyJSON, let structuredJSONOverride {
                    normalized.structuredJSONOverride = structuredJSONOverride
                }

                if existing == nil,
                   let validationError = ProviderConfigurationStore.validateEndpointConfiguration(normalized) {
                    self.lastEndpointsPersistenceErrorDescription = validationError.localizedDescription
                    noteEndpointsConvergenceStateChanged()
                    return (true, false, normalized)
                }

                if let seq = operationSequence {
                    if applyVision {
                        latestVisionOverrideSequenceByID[endpointID] = max(latestVisionOverrideSequenceByID[endpointID] ?? 0, seq)
                    }
                    if applyJSON {
                        latestStructuredJSONOverrideSequenceByID[endpointID] = max(latestStructuredJSONOverrideSequenceByID[endpointID] ?? 0, seq)
                    }
                }

                let didMutateState = (existing != normalized)
                if !hasLoadedPersistedEndpoints && (applyVision || applyJSON) {
                    pendingUnloadedEndpointOperations.append(
                        .capabilityOverride(
                            endpointID: endpointID,
                            fallbackConfiguration: fallbackConfiguration,
                            visionOverride: applyVision ? visionOverride : nil,
                            structuredJSONOverride: applyJSON ? structuredJSONOverride : nil
                        )
                    )
                }
                if didMutateState {
                    if let freshIndex = endpoints.firstIndex(where: { $0.id == endpointID }) {
                        endpoints[freshIndex] = normalized
                    } else {
                        endpoints.append(normalized)
                    }
                    if let injected = self.directInjectedBackend,
                       let injectedEndpointID = injected.backend.id.configuredEndpointID,
                       injectedEndpointID == endpointID {
                        self.directInjectedBackend = nil
                    }
                    mutatedEndpointIDs.insert(endpointID)
                    endpointMutationVersion &+= 1
                    stateVersion &+= 1
                    handleEndpointsCollectionMutated()
                }

                return (false, didMutateState, normalized)
            }
        }

        if !mutationResult.staleRejected
            && (mutationResult.didMutateState
                || lastEndpointsPersistenceErrorDescription != nil
                || needsPersistAfterEndpointsLoad) {
            await persistEndpointsUntilConverged()
        }
        if hasLoadedPersistedEndpoints
            && !pendingOrphanOriginCandidates.isEmpty
            && pendingDeferredKeyOperations.isEmpty
            && inFlightDeferredKeyFlushTask == nil {
            _ = await flushPendingOrphanOriginCleanupIfPersisted()
        }

        let snapshot = await buildConsistentEndpointOutcomeSnapshot(
            targetEndpointID: mutationResult.didMutateState ? endpointID : nil,
            activeCustomRuleCount: activeCustomRuleCount,
            readinessController: readinessController,
            coordinatorSelection: coordinatorSelection,
            coordinatorAdoptedState: coordinatorAdoptedState
        )

        return EndpointUpsertOutcome(
            endpoints: snapshot.endpoints,
            updatedConfiguration: mutationResult.normalized,
            didClearPreviousOriginKey: false,
            keychainPersistenceMode: snapshot.keychainPersistenceMode,
            ollamaLocalityStatuses: snapshot.localities,
            activeSelectionResolution: snapshot.activeResolution,
            endpointKeyRevisions: snapshot.keyRevisions,
            endpointActiveOriginKeyRevisions: snapshot.activeOriginKeyRevisions,
            controllerStateVersion: snapshot.controllerStateVersion,
            selectionStateVersion: snapshot.selectionStateVersion,
            hasLoadedPersistedEndpoints: snapshot.hasLoadedPersistedEndpoints,
            hasPendingEndpointsConvergence: snapshot.hasPendingEndpointsConvergence,
            endpointsConvergenceSequence: snapshot.endpointsConvergenceSequence,
            ollamaLocalityObservationSequences: snapshot.localityObservationSequences,
            keychainModeObservationSequence: snapshot.keychainModeObservationSequence
        )
    }

    public func acknowledgeExternalRoute(
        for endpointID: UUID,
        expectedRoute: OllamaRouteDescriptor? = nil,
        activeCustomRuleCount: Int = 0,
        readinessController: SystemReadinessController,
        coordinatorSelection: SavedModelSelection? = nil,
        operationSequence: UInt64? = nil,
        coordinatorAdoptedState: CoordinatorAdoptedModelState? = nil
    ) async -> ExternalRouteAcknowledgementOutcome {
        await ensurePersistedConfigurationLoadedIfNeeded()

        let ackResult: (didAcknowledge: Bool, didMutate: Bool) = await withEndpointMutationLock(for: endpointID) {
            if let seq = operationSequence,
               seq < max(latestEndpointOperationSequenceByID[endpointID] ?? 0, latestAckSequenceByID[endpointID] ?? 0) {
                return (false, false)
            }
            guard let index = endpoints.firstIndex(where: { $0.id == endpointID }) else {
                return (false, false)
            }
            guard let expectedRoute,
                  expectedRoute.canonicalOrigin != nil,
                  OllamaRouteDescriptor(endpoint: endpoints[index]) == expectedRoute else {
                return (false, false)
            }
            let matchedRoute = expectedRoute
            if let seq = operationSequence {
                latestAckSequenceByID[endpointID] = max(latestAckSequenceByID[endpointID] ?? 0, seq)
            }
            if endpoints[index].externalRouteAcknowledged {
                return (true, false)
            }
            endpoints[index].externalRouteAcknowledged = true
            if !hasLoadedPersistedEndpoints {
                pendingUnloadedEndpointOperations.append(
                    .externalRouteAck(
                        endpointID: endpointID,
                        expectedRoute: matchedRoute
                    )
                )
            }
            if let injected = self.directInjectedBackend,
               let injectedEndpointID = injected.backend.id.configuredEndpointID,
               injectedEndpointID == endpointID {
                self.directInjectedBackend = nil
            }
            mutatedEndpointIDs.insert(endpointID)
            endpointMutationVersion &+= 1
            stateVersion &+= 1
            handleEndpointsCollectionMutated()
            return (true, true)
        }

        if ackResult.didMutate
            || (ackResult.didAcknowledge
                && (lastEndpointsPersistenceErrorDescription != nil || needsPersistAfterEndpointsLoad)) {
            await persistEndpointsUntilConverged()
        }
        if hasLoadedPersistedEndpoints
            && !pendingOrphanOriginCandidates.isEmpty
            && pendingDeferredKeyOperations.isEmpty
            && inFlightDeferredKeyFlushTask == nil {
            _ = await flushPendingOrphanOriginCleanupIfPersisted()
        }

        let snapshot = await buildConsistentEndpointOutcomeSnapshot(
            targetEndpointID: ackResult.didMutate ? endpointID : nil,
            activeCustomRuleCount: activeCustomRuleCount,
            readinessController: readinessController,
            coordinatorSelection: coordinatorSelection,
            coordinatorAdoptedState: coordinatorAdoptedState
        )

        return ExternalRouteAcknowledgementOutcome(
            endpoints: snapshot.endpoints,
            didAcknowledge: ackResult.didAcknowledge,
            ollamaLocalityStatuses: snapshot.localities,
            activeSelectionResolution: snapshot.activeResolution,
            endpointKeyRevisions: snapshot.keyRevisions,
            endpointActiveOriginKeyRevisions: snapshot.activeOriginKeyRevisions,
            controllerStateVersion: snapshot.controllerStateVersion,
            selectionStateVersion: snapshot.selectionStateVersion,
            keychainPersistenceMode: snapshot.keychainPersistenceMode,
            hasLoadedPersistedEndpoints: snapshot.hasLoadedPersistedEndpoints,
            hasPendingEndpointsConvergence: snapshot.hasPendingEndpointsConvergence,
            endpointsConvergenceSequence: snapshot.endpointsConvergenceSequence,
            ollamaLocalityObservationSequences: snapshot.localityObservationSequences,
            keychainModeObservationSequence: snapshot.keychainModeObservationSequence
        )
    }

    public func endpoint(for id: UUID) async -> EndpointConfiguration? {
        await ensurePersistedConfigurationLoadedIfNeeded()
        return endpoints.first(where: { $0.id == id })
    }

    private func allocateKeychainModeSequence() -> UInt64 {
        nextKeychainModeSequence &+= 1
        return nextKeychainModeSequence
    }

    private func allocateInternalOriginKeyOrder() -> UInt64 {
        internalOriginKeyOrderCounter &+= 1
        return internalOriginKeyOrderCounter
    }

    private func syncLastKeychainErrorDescription() {
        self.lastKeychainErrorDescription = activeKeychainErrors
            .max(by: { $0.errorSequence < $1.errorSequence })?
            .message
    }

    private static func keyOperation(
        sequence opSeq: UInt64?,
        internalOrder opOrder: UInt64,
        supersedes error: ActiveKeychainError
    ) -> Bool {
        if let opSeq, let errSeq = error.operationSequence {
            return opSeq > errSeq || (opSeq == errSeq && opOrder >= error.internalOrder)
        }
        return opOrder >= error.internalOrder
    }

    private func recordKeychainError(
        originKey: String,
        kind: KeychainErrorOperationKind,
        operationID: UUID,
        operationSequence: UInt64?,
        internalOrder: UInt64,
        message: String
    ) {
        keychainErrorSequenceCounter &+= 1
        switch kind {
        case .directMutation:
            activeKeychainErrors.removeAll { existing in
                guard existing.originKey == originKey && existing.kind == .directMutation else {
                    return false
                }
                if let opSeq = operationSequence, let errSeq = existing.operationSequence {
                    return opSeq > errSeq || (opSeq == errSeq && internalOrder >= existing.internalOrder)
                }
                if operationSequence == nil && existing.operationSequence == nil {
                    return internalOrder >= existing.internalOrder
                }
                return false
            }
        case .orphanCleanup:
            activeKeychainErrors.removeAll { $0.originKey == originKey && $0.kind == .orphanCleanup }
        case .deferredFlush:
            activeKeychainErrors.removeAll { $0.kind == .deferredFlush && $0.operationID == operationID }
        }
        activeKeychainErrors.append(
            ActiveKeychainError(
                originKey: originKey,
                kind: kind,
                operationID: operationID,
                errorSequence: keychainErrorSequenceCounter,
                operationSequence: operationSequence,
                internalOrder: internalOrder,
                message: message
            )
        )
        syncLastKeychainErrorDescription()
    }

    private func resolveKeychainErrors(
        originKey: String,
        kinds: Set<KeychainErrorOperationKind>
    ) {
        activeKeychainErrors.removeAll { $0.originKey == originKey && kinds.contains($0.kind) }
        syncLastKeychainErrorDescription()
    }

    private func resolveDirectMutationAndOrphanKeychainErrors(
        originKey: String,
        operationSequence: UInt64?,
        internalOrder: UInt64
    ) {
        activeKeychainErrors.removeAll { error in
            guard error.originKey == originKey else { return false }
            switch error.kind {
            case .orphanCleanup:
                return true
            case .directMutation:
                return Self.keyOperation(
                    sequence: operationSequence,
                    internalOrder: internalOrder,
                    supersedes: error
                )
            case .deferredFlush:
                return false
            }
        }
        syncLastKeychainErrorDescription()
    }

    private func resolveDeferredKeychainError(operationID: UUID) {
        activeKeychainErrors.removeAll { $0.kind == .deferredFlush && $0.operationID == operationID }
        syncLastKeychainErrorDescription()
    }

    private func resolveDeferredKeychainErrorAndSupersededDirectErrors(
        for op: PendingDeferredKeyOperation
    ) {
        let originKey = op.canonicalOrigin.originString
        activeKeychainErrors.removeAll { error in
            if error.kind == .deferredFlush && error.operationID == op.id {
                return true
            }
            if error.kind == .directMutation && error.originKey == originKey {
                return Self.keyOperation(
                    sequence: op.operationSequence,
                    internalOrder: op.internalOrder,
                    supersedes: error
                )
            }
            return false
        }
        syncLastKeychainErrorDescription()
    }

    private func hasPendingUnloadedKeyOperation(for origin: CanonicalOrigin) -> Bool {
        pendingUnloadedEndpointOperations.contains { op in
            switch op {
            case .insertOnlyIfAbsent(let candidate, let deferredAPIKey, _, _):
                return deferredAPIKey != nil && candidate.preset.usesStoredAPIKey && candidate.canonicalOrigin == origin
            case .fullUpsert(_, let deferredKeyOp):
                return deferredKeyOp?.canonicalOrigin == origin
            case .deferredKeyOperation(let deferredKeyOp):
                return deferredKeyOp.canonicalOrigin == origin
            case .capabilityOverride, .externalRouteAck:
                return false
            }
        }
    }

    private func recordEndpointKeyRevisionsAndInvalidateInjectedBackend(
        directlyAffectedEndpointIDs: Set<UUID>,
        affectedOrigins: Set<CanonicalOrigin> = [],
        commitKeyOrder: UInt64,
        isOrphanCleanup: Bool = false
    ) {
        endpointKeyRevisionVersion &+= 1
        var affectedIDs = directlyAffectedEndpointIDs
        var activeOriginAffectedIDs: Set<UUID> = isOrphanCleanup ? [] : directlyAffectedEndpointIDs
        if !affectedOrigins.isEmpty {
            for endpoint in endpoints {
                if endpoint.preset.usesStoredAPIKey, let origin = endpoint.canonicalOrigin, affectedOrigins.contains(origin) {
                    affectedIDs.insert(endpoint.id)
                    activeOriginAffectedIDs.insert(endpoint.id)
                }
            }
        }
        for affectedID in affectedIDs {
            endpointKeyRevisionByID[affectedID, default: 0] &+= 1
        }
        for activeID in activeOriginAffectedIDs {
            endpointActiveOriginKeyRevisionByID[activeID, default: 0] &+= 1
        }
        if !hasLoadedPersistedEndpoints && !isOrphanCleanup {
            for origin in affectedOrigins {
                preLoadCommittedKeyMutationsByOrigin[origin] = (
                    commitOrder: commitKeyOrder,
                    notifiedEndpointIDs: affectedIDs
                )
            }
        }
        if let injected = self.directInjectedBackend,
           let injectedEndpointID = injected.backend.id.configuredEndpointID,
           commitKeyOrder > injected.injectedAtKeyOrder {
            let injectedCurrentlyOnAffectedOrigin = endpoints
                .first(where: { $0.id == injectedEndpointID && $0.preset.usesStoredAPIKey })?
                .canonicalOrigin
                .map { affectedOrigins.contains($0) } ?? false
            let shouldInvalidate = injectedCurrentlyOnAffectedOrigin
                || (!isOrphanCleanup && directlyAffectedEndpointIDs.contains(injectedEndpointID))
            if shouldInvalidate {
                self.directInjectedBackend = nil
            }
        }
    }

    private func recordOriginKeyOrder(
        originKey: String,
        operationSequence: UInt64?,
        internalOrder: UInt64
    ) {
        latestInternalOriginKeyOrderByOrigin[originKey] = max(
            latestInternalOriginKeyOrderByOrigin[originKey] ?? 0,
            internalOrder
        )
        if let seq = operationSequence {
            maxObservedExplicitSequenceByOrigin[originKey] = max(
                maxObservedExplicitSequenceByOrigin[originKey] ?? 0,
                seq
            )
            if let prev = latestSequencedOriginKeyByOrigin[originKey] {
                if seq > prev.sequence || (seq == prev.sequence && internalOrder > prev.internalOrder) {
                    latestSequencedOriginKeyByOrigin[originKey] = (sequence: seq, internalOrder: internalOrder)
                }
            } else {
                latestSequencedOriginKeyByOrigin[originKey] = (sequence: seq, internalOrder: internalOrder)
            }
        } else {
            latestUnsequencedOriginKeyOrderByOrigin[originKey] = max(
                latestUnsequencedOriginKeyOrderByOrigin[originKey] ?? 0,
                internalOrder
            )
        }
    }

    private func isDeferredKeyOperationStructurallyEligible(_ op: PendingDeferredKeyOperation) -> Bool {
        guard endpoints.contains(where: { $0.id == op.endpointID && $0.preset.usesStoredAPIKey && $0.canonicalOrigin == op.canonicalOrigin }) else {
            return false
        }
        if op.trimmedAPIKey.isEmpty,
           !op.allowClearWhenShared,
           endpoints.contains(where: { $0.id != op.endpointID && $0.preset.usesStoredAPIKey && $0.canonicalOrigin == op.canonicalOrigin }) {
            return false
        }
        return true
    }

    private func isDeferredKeyOperationSuperseded(_ op: PendingDeferredKeyOperation) -> Bool {
        let key = op.canonicalOrigin.originString
        if let seq = op.operationSequence {
            if let maxObservedSeq = maxObservedExplicitSequenceByOrigin[key], seq < maxObservedSeq {
                return true
            }
            if let latest = latestSequencedOriginKeyByOrigin[key],
               seq < latest.sequence || (seq == latest.sequence && op.internalOrder < latest.internalOrder) {
                return true
            }
            if let latestUnseq = latestUnsequencedOriginKeyOrderByOrigin[key], op.internalOrder < latestUnseq {
                return true
            }
            return false
        } else {
            if let latestInternal = latestInternalOriginKeyOrderByOrigin[key], op.internalOrder < latestInternal {
                return true
            }
            return false
        }
    }

    private func isDeferredKeyOperationExecutable(_ op: PendingDeferredKeyOperation) -> Bool {
        isDeferredKeyOperationStructurallyEligible(op) && !isDeferredKeyOperationSuperseded(op)
    }

    private func pruneNonExecutablePendingDeferredKeyOperations() {
        guard hasLoadedPersistedEndpoints,
              inFlightDeferredKeyFlushTask == nil,
              !pendingDeferredKeyOperations.isEmpty else {
            return
        }
        let orderedOps = pendingDeferredKeyOperations.sorted { $0.internalOrder < $1.internalOrder }
        var remaining: [PendingDeferredKeyOperation] = []
        remaining.reserveCapacity(orderedOps.count)
        for op in orderedOps {
            if isDeferredKeyOperationStructurallyEligible(op) {
                if isDeferredKeyOperationSuperseded(op) {
                    if let seq = op.operationSequence {
                        let originKey = op.canonicalOrigin.originString
                        maxObservedExplicitSequenceByOrigin[originKey] = max(
                            maxObservedExplicitSequenceByOrigin[originKey] ?? 0,
                            seq
                        )
                    }
                    resolveDeferredKeychainError(operationID: op.id)
                    continue
                }
                remaining.append(op)
            } else {
                resolveDeferredKeychainError(operationID: op.id)
            }
        }
        pendingDeferredKeyOperations = remaining
        if remaining.count != orderedOps.count {
            noteEndpointsConvergenceStateChanged()
        }
    }

    private func handleEndpointsCollectionMutated() {
        pruneNonExecutablePendingDeferredKeyOperations()
    }

    private func recordObservedKeychainMode(
        _ mode: KeychainPersistenceMode,
        sequence: UInt64
    ) -> (mode: KeychainPersistenceMode, sequence: UInt64) {
        if sequence >= latestKeychainModeSequence {
            latestKeychainModeSequence = sequence
            self.keychainPersistenceMode = mode
            return (mode, sequence)
        }
        return (self.keychainPersistenceMode, latestKeychainModeSequence)
    }

    private func observeCurrentKeychainMode() async -> (mode: KeychainPersistenceMode, sequence: UInt64) {
        let obsSeq = allocateKeychainModeSequence()
        let observed = await backendBuilder.currentKeychainMode()
        return recordObservedKeychainMode(observed, sequence: obsSeq)
    }

    public func refreshKeychainModeWithSequence() async -> (mode: KeychainPersistenceMode, sequence: UInt64) {
        await observeCurrentKeychainMode()
    }

    public func refreshKeychainMode() async -> KeychainPersistenceMode {
        await refreshKeychainModeWithSequence().mode
    }

    // MARK: - Helpers

    public static func selection(matching backendID: BackendID) -> SavedModelSelection {
        switch backendID {
        case .appleFoundationModels:
            return .appleFoundationModels
        case .openAICompatible(let endpointID),
             .codexCLI(let endpointID),
             .claudeCodeCLI(let endpointID),
             .anthropicAPI(let endpointID),
             .geminiVertex(let endpointID),
             .openCode(let endpointID):
            return .configuredEndpoint(endpointID: endpointID)
        }
    }

    public static func backendMatchesSelection(
        backend: any ModelBackend,
        selection: SavedModelSelection
    ) -> Bool {
        switch (backend.id, selection) {
        case (.appleFoundationModels, .appleFoundationModels):
            return true
        case (.openAICompatible(let backendEndpointID), .configuredEndpoint(let selectedEndpointID)),
             (.codexCLI(let backendEndpointID), .configuredEndpoint(let selectedEndpointID)),
             (.claudeCodeCLI(let backendEndpointID), .configuredEndpoint(let selectedEndpointID)),
             (.anthropicAPI(let backendEndpointID), .configuredEndpoint(let selectedEndpointID)),
             (.geminiVertex(let backendEndpointID), .configuredEndpoint(let selectedEndpointID)),
             (.openCode(let backendEndpointID), .configuredEndpoint(let selectedEndpointID)):
            return backendEndpointID == selectedEndpointID
        default:
            return false
        }
    }

    private func withEndpointMutationLock<T>(
        for endpointID: UUID,
        _ body: () async -> T
    ) async -> T {
        if lockedEndpointIDs.contains(endpointID) {
            await withCheckedContinuation { continuation in
                endpointLockWaiters[endpointID, default: []].append(continuation)
            }
        } else {
            lockedEndpointIDs.insert(endpointID)
        }
        defer {
            if var waiters = endpointLockWaiters[endpointID], !waiters.isEmpty {
                let next = waiters.removeFirst()
                if waiters.isEmpty {
                    endpointLockWaiters.removeValue(forKey: endpointID)
                } else {
                    endpointLockWaiters[endpointID] = waiters
                }
                next.resume()
            } else {
                lockedEndpointIDs.remove(endpointID)
            }
        }
        return await body()
    }

    private func withOriginMutationLocks<T>(
        for origins: [CanonicalOrigin],
        _ body: () async -> T
    ) async -> T {
        let sortedOriginKeys = Array(Set(origins.map(\.originString))).sorted()
        for originKey in sortedOriginKeys {
            if lockedOriginStrings.contains(originKey) {
                let contentionHook = onOriginLockContentionForTesting
                await withCheckedContinuation { continuation in
                    originLockWaiters[originKey, default: []].append(continuation)
                    contentionHook?(originKey)
                }
            } else {
                lockedOriginStrings.insert(originKey)
            }
        }
        defer {
            for originKey in sortedOriginKeys.reversed() {
                if var waiters = originLockWaiters[originKey], !waiters.isEmpty {
                    let next = waiters.removeFirst()
                    if waiters.isEmpty {
                        originLockWaiters.removeValue(forKey: originKey)
                    } else {
                        originLockWaiters[originKey] = waiters
                    }
                    next.resume()
                } else {
                    lockedOriginStrings.remove(originKey)
                }
            }
        }
        return await body()
    }

    private func persistEndpointsUntilConverged() async {
        guard hasLoadedPersistedEndpoints else {
            needsPersistAfterEndpointsLoad = true
            lastEndpointsPersistenceErrorDescription = lastEndpointsLoadErrorDescription ?? "Persisted endpoints not yet loaded."
            noteEndpointsConvergenceStateChanged()
            return
        }
        guard pendingDeferredKeyOperations.isEmpty && inFlightDeferredKeyFlushTask == nil else {
            needsPersistAfterEndpointsLoad = true
            noteEndpointsConvergenceStateChanged()
            return
        }
        while true {
            guard pendingDeferredKeyOperations.isEmpty && inFlightDeferredKeyFlushTask == nil else {
                needsPersistAfterEndpointsLoad = true
                noteEndpointsConvergenceStateChanged()
                return
            }
            let versionBeforeSave = self.endpointMutationVersion
            let snapshotToSave = self.endpoints
            nextSaveEndpointsEpoch &+= 1
            let saveStartEpoch = nextSaveEndpointsEpoch
            activeInFlightSaveEndpointsCount += 1
            noteEndpointsConvergenceStateChanged()
            let saveSucceeded: Bool
            var nonRetryableRejection = false
            do {
                try await configurationStore.saveEndpoints(snapshotToSave)
                saveSucceeded = true
            } catch {
                saveSucceeded = false
                self.lastEndpointsPersistenceErrorDescription = error.localizedDescription
                if Self.isNonRetryableConfigurationRejection(error) {
                    nonRetryableRejection = true
                } else {
                    self.needsPersistAfterEndpointsLoad = true
                }
            }
            activeInFlightSaveEndpointsCount -= 1

            if saveSucceeded {
                pendingKeychainRollbacks.removeAll { $0.mutationVersion <= versionBeforeSave }
                if versionBeforeSave < self.endpointMutationVersion {
                    nextSaveEndpointsEpoch &+= 1
                    self.lastStaleSaveCompletionEpoch = nextSaveEndpointsEpoch
                    self.lastPersistedEndpointMutationVersion = versionBeforeSave
                    self.lastPersistedEndpointsSnapshot = snapshotToSave
                    self.needsPersistAfterEndpointsLoad = true
                } else if saveStartEpoch > self.lastStaleSaveCompletionEpoch {
                    if versionBeforeSave >= self.lastPersistedEndpointMutationVersion {
                        self.lastPersistedEndpointMutationVersion = versionBeforeSave
                        self.lastPersistedEndpointsSnapshot = snapshotToSave
                        self.lastCleanPersistedSaveStartEpoch = max(self.lastCleanPersistedSaveStartEpoch, saveStartEpoch)
                    }
                    if self.endpointMutationVersion == versionBeforeSave {
                        self.lastEndpointsPersistenceErrorDescription = nil
                        self.needsPersistAfterEndpointsLoad = false
                    }
                }
                noteEndpointsConvergenceStateChanged()
                if self.endpointMutationVersion == versionBeforeSave {
                    let alreadyCleanlyPersisted = (self.lastPersistedEndpointMutationVersion == versionBeforeSave)
                        && (self.lastCleanPersistedSaveStartEpoch > self.lastStaleSaveCompletionEpoch)
                    if alreadyCleanlyPersisted {
                        break
                    }
                    continue
                }
            } else if nonRetryableRejection {
                if self.endpointMutationVersion == versionBeforeSave {
                    let toRollback = pendingKeychainRollbacks.filter { $0.mutationVersion <= versionBeforeSave }
                    pendingKeychainRollbacks.removeAll { $0.mutationVersion <= versionBeforeSave }
                    self.endpoints = self.lastPersistedEndpointsSnapshot ?? []
                    self.endpointMutationVersion &+= 1
                    self.stateVersion &+= 1
                    self.lastPersistedEndpointMutationVersion = self.endpointMutationVersion
                    self.needsPersistAfterEndpointsLoad = false
                    nextSaveEndpointsEpoch &+= 1
                    self.lastCleanPersistedSaveStartEpoch = nextSaveEndpointsEpoch
                    handleEndpointsCollectionMutated()
                    noteEndpointsConvergenceStateChanged()

                    var grouped: [String: (origin: CanonicalOrigin, storageURL: URL, previousKey: PreviousKeySnapshot, operationSequence: UInt64?, maxInternalOrder: UInt64)] = [:]
                    var orderList: [String] = []
                    for entry in toRollback {
                        if var existing = grouped[entry.originKey] {
                            existing.maxInternalOrder = max(existing.maxInternalOrder, entry.internalOrder)
                            grouped[entry.originKey] = existing
                        } else {
                            grouped[entry.originKey] = (entry.origin, entry.storageURL, entry.previousKey, entry.operationSequence, entry.internalOrder)
                            orderList.append(entry.originKey)
                        }
                    }
                    for originKey in orderList.reversed() {
                        guard let item = grouped[originKey] else { continue }
                        await withOriginMutationLocks(for: [item.origin]) {
                            guard (latestInternalOriginKeyOrderByOrigin[originKey] ?? 0) <= item.maxInternalOrder else { return }
                            await applySingleKeychainRollback(
                                originKey: originKey, storageURL: item.storageURL,
                                previousKey: item.previousKey, operationSequence: item.operationSequence,
                                internalOrder: item.maxInternalOrder
                            )
                        }
                    }
                    break
                }
                noteEndpointsConvergenceStateChanged()
            } else {
                noteEndpointsConvergenceStateChanged()
                if self.endpointMutationVersion == versionBeforeSave {
                    break
                }
            }
        }
    }

    private func applySingleKeychainRollback(
        originKey: String,
        storageURL: URL,
        previousKey: PreviousKeySnapshot,
        operationSequence: UInt64?,
        internalOrder: UInt64
    ) async {
        switch previousKey {
        case .unreadable:
            recordKeychainError(
                originKey: originKey, kind: .directMutation, operationID: UUID(),
                operationSequence: operationSequence, internalOrder: internalOrder,
                message: "Unable to restore previous API key after rejected configuration save because prior value could not be read."
            )
        case .value(let prev):
            do {
                _ = try await backendBuilder.storeAPIKey(prev, for: storageURL)
            } catch {
                recordKeychainError(
                    originKey: originKey, kind: .directMutation, operationID: UUID(),
                    operationSequence: operationSequence, internalOrder: internalOrder,
                    message: error.localizedDescription
                )
            }
        case .absent:
            do {
                try await backendBuilder.clearAPIKey(for: storageURL)
            } catch {
                recordKeychainError(
                    originKey: originKey, kind: .directMutation, operationID: UUID(),
                    operationSequence: operationSequence, internalOrder: internalOrder,
                    message: error.localizedDescription
                )
            }
        }
    }

    private static func isNonRetryableConfigurationRejection(_ error: any Error) -> Bool {
        guard let storeError = error as? ProviderConfigurationStoreError else { return false }
        switch storeError {
        case .credentialsProhibitedInConfiguration, .invalidEndpointConfiguration:
            return true
        default:
            return false
        }
    }

    private func canSafelyClearOrphanOriginsOnDisk() -> Bool {
        hasLoadedPersistedEndpoints
            && pendingDeferredKeyOperations.isEmpty
            && inFlightDeferredKeyFlushTask == nil
            && activeInFlightSaveEndpointsCount == 0
            && !needsPersistAfterEndpointsLoad
            && lastEndpointsPersistenceErrorDescription == nil
            && endpointMutationVersion == lastPersistedEndpointMutationVersion
            && lastCleanPersistedSaveStartEpoch > lastStaleSaveCompletionEpoch
            && lastPersistedEndpointsSnapshot != nil
    }

    private func flushPendingOrphanOriginCleanupIfPersisted(
        additionalAffectedEndpointIDsByOrigin: [CanonicalOrigin: Set<UUID>] = [:]
    ) async -> Set<CanonicalOrigin> {
        guard canSafelyClearOrphanOriginsOnDisk(),
              !pendingOrphanOriginCandidates.isEmpty else {
            return []
        }
        let sortedCandidates = Array(pendingOrphanOriginCandidates).sorted { $0.originString < $1.originString }
        pendingOrphanOriginCandidates.removeAll()
        activeInFlightOrphanCleanupCount += 1
        noteEndpointsConvergenceStateChanged()
        defer {
            activeInFlightOrphanCleanupCount -= 1
            noteEndpointsConvergenceStateChanged()
        }

        return await withOriginMutationLocks(for: sortedCandidates) {
            guard canSafelyClearOrphanOriginsOnDisk(),
                  let persisted = lastPersistedEndpointsSnapshot else {
                pendingOrphanOriginCandidates.formUnion(sortedCandidates)
                noteEndpointsConvergenceStateChanged()
                return []
            }

            var clearedOrigins: Set<CanonicalOrigin> = []
            var affectedIDsByClearedOrigin: [CanonicalOrigin: Set<UUID>] = [:]
            for origin in sortedCandidates {
                if endpoints.contains(where: { $0.preset.usesStoredAPIKey && $0.canonicalOrigin == origin }) {
                    if !pendingOrphanOriginCandidates.contains(origin) {
                        pendingOrphanAffectedEndpointIDsByOrigin.removeValue(forKey: origin)
                    }
                    resolveKeychainErrors(originKey: origin.originString, kinds: [.orphanCleanup])
                    continue
                }
                if persisted.contains(where: { $0.preset.usesStoredAPIKey && $0.canonicalOrigin == origin }) {
                    pendingOrphanOriginCandidates.insert(origin)
                    noteEndpointsConvergenceStateChanged()
                    continue
                }
                guard let originURL = URL(string: origin.originString) else {
                    pendingOrphanAffectedEndpointIDsByOrigin.removeValue(forKey: origin)
                    resolveKeychainErrors(originKey: origin.originString, kinds: [.orphanCleanup])
                    continue
                }
                do {
                    try await backendBuilder.clearAPIKey(for: originURL)
                    resolveKeychainErrors(originKey: origin.originString, kinds: [.orphanCleanup, .directMutation])
                    clearedOrigins.insert(origin)
                    var mergedIDs = pendingOrphanAffectedEndpointIDsByOrigin.removeValue(forKey: origin) ?? []
                    if let extraIDs = additionalAffectedEndpointIDsByOrigin[origin] {
                        mergedIDs.formUnion(extraIDs)
                    }
                    affectedIDsByClearedOrigin[origin] = mergedIDs
                } catch {
                    pendingOrphanOriginCandidates.insert(origin)
                    noteEndpointsConvergenceStateChanged()
                    recordKeychainError(
                        originKey: origin.originString,
                        kind: .orphanCleanup,
                        operationID: UUID(),
                        operationSequence: nil,
                        internalOrder: allocateInternalOriginKeyOrder(),
                        message: error.localizedDescription
                    )
                }
            }

            if !clearedOrigins.isEmpty {
                for clearedOrigin in clearedOrigins {
                    orphanClearSequence &+= 1
                    lastClearedOrphanOriginSequenceByOrigin[clearedOrigin] = orphanClearSequence
                }
                var affectedIDs: Set<UUID> = []
                for clearedOrigin in clearedOrigins {
                    if let mergedIDs = affectedIDsByClearedOrigin[clearedOrigin] {
                        affectedIDs.formUnion(mergedIDs)
                    }
                }
                recordEndpointKeyRevisionsAndInvalidateInjectedBackend(
                    directlyAffectedEndpointIDs: affectedIDs,
                    affectedOrigins: clearedOrigins,
                    commitKeyOrder: allocateInternalOriginKeyOrder(),
                    isOrphanCleanup: true
                )
                stateVersion &+= 1
            }
            return clearedOrigins
        }
    }

    private func currentResolutionSnapshotVersion() -> ResolutionSnapshotVersion {
        ResolutionSnapshotVersion(
            stateVersion: stateVersion,
            latestSelectionSequence: latestSelectionSequence,
            selectionPersistenceVersion: selectionPersistenceVersion,
            selectionStateVersion: selectionStateVersion,
            endpointMutationVersion: endpointMutationVersion,
            endpointKeyRevisionVersion: endpointKeyRevisionVersion,
            hasLoadedPersistedEndpoints: hasLoadedPersistedEndpoints,
            hasLoadedPersistedSelection: hasLoadedPersistedSelection,
            hasExplicitSelectionMutation: hasExplicitSelectionMutation,
            hasPendingEndpointsConvergence: hasPendingEndpointsConvergence,
            endpointsConvergenceSequence: endpointsConvergenceSequence
        )
    }

    private func mergePersistedEndpointsIfNeeded(
        _ loadedEndpoints: [EndpointConfiguration],
        loadErrorDescription: String?
    ) {
        guard !hasLoadedPersistedEndpoints else {
            return
        }
        if let loadErrorDescription {
            lastEndpointsLoadErrorDescription = loadErrorDescription
            return
        }
        lastEndpointsLoadErrorDescription = nil
        let before = endpoints
        var merged = loadedEndpoints
        for operation in pendingUnloadedEndpointOperations {
            switch operation {
            case .insertOnlyIfAbsent(let candidate, let deferredAPIKey, let opSeq, let internalOrder):
                if !merged.contains(where: { $0.id == candidate.id }) {
                    var inserted = candidate
                    if inserted.preset == .ollama {
                        inserted.externalRouteAcknowledged = false
                    }
                    merged.append(inserted)
                    if let deferredAPIKey,
                       inserted.preset.usesStoredAPIKey,
                       let storageURL = Self.originStorageURL(for: inserted),
                       let origin = inserted.canonicalOrigin {
                        pendingDeferredKeyOperations.append(
                            PendingDeferredKeyOperation(
                                endpointID: inserted.id,
                                canonicalOrigin: origin,
                                storageURL: storageURL,
                                trimmedAPIKey: deferredAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
                                operationSequence: opSeq,
                                internalOrder: internalOrder ?? allocateInternalOriginKeyOrder(),
                                allowClearWhenShared: false
                            )
                        )
                    }
                }
            case .fullUpsert(let updated, let deferredKeyOp):
                pendingDeferredKeyOperations.removeAll {
                    $0.endpointID == updated.id && (!updated.preset.usesStoredAPIKey || $0.canonicalOrigin != updated.canonicalOrigin)
                }
                let existingPersistedOnDisk = loadedEndpoints.first(where: { $0.id == updated.id })
                let existingInMerged: EndpointConfiguration?
                if let idx = merged.firstIndex(where: { $0.id == updated.id }) {
                    let persisted = merged[idx]
                    existingInMerged = persisted
                    if persisted.preset.usesStoredAPIKey,
                       let persistedOrigin = persisted.canonicalOrigin,
                       (!updated.preset.usesStoredAPIKey || persistedOrigin != updated.canonicalOrigin) {
                        pendingOrphanOriginCandidates.insert(persistedOrigin)
                        pendingOrphanAffectedEndpointIDsByOrigin[persistedOrigin, default: []].insert(updated.id)
                    }
                    var applied = updated
                    if applied.preset == .ollama {
                        let routeOrPresetChanged = OllamaRouteDescriptor(endpoint: persisted)
                            != OllamaRouteDescriptor(endpoint: applied)
                        if routeOrPresetChanged || !persisted.externalRouteAcknowledged {
                            applied.externalRouteAcknowledged = false
                        }
                    } else if (persisted.modelIdentifier != updated.modelIdentifier
                                  || persisted.canonicalOrigin != updated.canonicalOrigin
                                  || persisted.baseURLString != updated.baseURLString
                                  || persisted.apiStyle != updated.apiStyle
                                  || persisted.modelSpeedTier != updated.modelSpeedTier
                                  || persisted.vertexProjectID != updated.vertexProjectID
                                  || persisted.vertexLocation != updated.vertexLocation
                                  || persisted.openCodeProviderID != updated.openCodeProviderID),
                              persisted.externalRouteAcknowledged && updated.externalRouteAcknowledged {
                        applied.externalRouteAcknowledged = false
                    }
                    merged[idx] = applied
                } else {
                    existingInMerged = nil
                    var inserted = updated
                    if inserted.preset == .ollama {
                        inserted.externalRouteAcknowledged = false
                    }
                    merged.append(inserted)
                }
                if updated.preset.usesStoredAPIKey, var deferredOp = deferredKeyOp {
                    if deferredOp.trimmedAPIKey.isEmpty {
                        if let persistedOnDisk = existingPersistedOnDisk,
                           let currentBeforeApply = existingInMerged {
                            deferredOp.allowClearWhenShared =
                                persistedOnDisk.preset.usesStoredAPIKey
                                && currentBeforeApply.preset.usesStoredAPIKey
                                && (persistedOnDisk.canonicalOrigin == updated.canonicalOrigin)
                                && (currentBeforeApply.canonicalOrigin == updated.canonicalOrigin)
                        } else {
                            deferredOp.allowClearWhenShared = false
                        }
                    } else {
                        deferredOp.allowClearWhenShared = false
                    }
                    pendingDeferredKeyOperations.append(deferredOp)
                }
            case .deferredKeyOperation(var deferredOp):
                let currentInMerged = merged.first(where: { $0.id == deferredOp.endpointID })
                guard currentInMerged?.preset.usesStoredAPIKey == true,
                      currentInMerged?.canonicalOrigin == deferredOp.canonicalOrigin else {
                    break
                }
                if deferredOp.trimmedAPIKey.isEmpty {
                    let persistedOnDisk = loadedEndpoints.first(where: { $0.id == deferredOp.endpointID })
                    deferredOp.allowClearWhenShared =
                        (persistedOnDisk?.preset.usesStoredAPIKey == true)
                        && (persistedOnDisk?.canonicalOrigin == deferredOp.canonicalOrigin)
                } else {
                    deferredOp.allowClearWhenShared = false
                }
                pendingDeferredKeyOperations.append(deferredOp)
            case .capabilityOverride(let endpointID, let fallbackConfiguration, let visionOverride, let structuredJSONOverride):
                if let idx = merged.firstIndex(where: { $0.id == endpointID }) {
                    if let visionOverride {
                        merged[idx].visionOverride = visionOverride
                    }
                    if let structuredJSONOverride {
                        merged[idx].structuredJSONOverride = structuredJSONOverride
                    }
                } else {
                    var inserted = fallbackConfiguration
                    inserted.id = endpointID
                    if inserted.preset == .ollama {
                        inserted.externalRouteAcknowledged = false
                    }
                    if let visionOverride {
                        inserted.visionOverride = visionOverride
                    }
                    if let structuredJSONOverride {
                        inserted.structuredJSONOverride = structuredJSONOverride
                    }
                    merged.append(inserted)
                }
            case .externalRouteAck(let endpointID, let expectedRoute):
                if let idx = merged.firstIndex(where: { $0.id == endpointID }),
                   expectedRoute.canonicalOrigin != nil,
                   OllamaRouteDescriptor(endpoint: merged[idx]) == expectedRoute {
                    merged[idx].externalRouteAcknowledged = true
                }
            }
        }
        pendingUnloadedEndpointOperations.removeAll()
        endpoints = merged
        hasLoadedPersistedEndpoints = true
        let preLoadMutations = preLoadCommittedKeyMutationsByOrigin
        preLoadCommittedKeyMutationsByOrigin.removeAll()
        for origin in preLoadMutations.keys.sorted(by: { $0.originString < $1.originString }) {
            guard let info = preLoadMutations[origin] else { continue }
            let newlyNotifiedIDs = Set(
                merged.compactMap { ep in
                    (ep.preset.usesStoredAPIKey && ep.canonicalOrigin == origin && !info.notifiedEndpointIDs.contains(ep.id)) ? ep.id : nil
                }
            )
            if !newlyNotifiedIDs.isEmpty {
                endpointKeyRevisionVersion &+= 1
                for epID in newlyNotifiedIDs {
                    endpointKeyRevisionByID[epID, default: 0] &+= 1
                    endpointActiveOriginKeyRevisionByID[epID, default: 0] &+= 1
                }
                stateVersion &+= 1
                if let injected = self.directInjectedBackend,
                   let injectedID = injected.backend.id.configuredEndpointID,
                   newlyNotifiedIDs.contains(injectedID),
                   info.commitOrder > injected.injectedAtKeyOrder {
                    self.directInjectedBackend = nil
                }
            }
        }
        lastPersistedEndpointsSnapshot = loadedEndpoints
        if endpoints != before {
            endpointMutationVersion &+= 1
            stateVersion &+= 1
        }
        if merged == loadedEndpoints {
            pendingKeychainRollbacks.removeAll { $0.mutationVersion <= self.endpointMutationVersion }
            needsPersistAfterEndpointsLoad = false
            lastEndpointsPersistenceErrorDescription = nil
            lastPersistedEndpointMutationVersion = self.endpointMutationVersion
            nextSaveEndpointsEpoch &+= 1
            lastCleanPersistedSaveStartEpoch = nextSaveEndpointsEpoch
        } else {
            needsPersistAfterEndpointsLoad = true
            if self.endpointMutationVersion == self.lastPersistedEndpointMutationVersion {
                self.endpointMutationVersion &+= 1
            }
        }
        noteEndpointsConvergenceStateChanged()
    }

    private func flushPendingDeferredKeyOperationsIfNeeded() async -> Bool {
        while let existing = inFlightDeferredKeyFlushTask {
            onWaitingForInFlightDeferredKeyFlushForTesting?()
            let existingSettled = await existing.value
            if !existingSettled {
                return false
            }
        }
        guard hasLoadedPersistedEndpoints else {
            return false
        }
        guard !pendingDeferredKeyOperations.isEmpty else {
            return true
        }

        let token = UUID()
        let flushTask = Task<Bool, Never> { [self] in
            await self.executePendingDeferredKeyOperationsFlush(token: token)
        }
        inFlightDeferredKeyFlushToken = token
        inFlightDeferredKeyFlushTask = flushTask
        noteEndpointsConvergenceStateChanged()
        let settled = await flushTask.value
        if inFlightDeferredKeyFlushToken == token {
            inFlightDeferredKeyFlushTask = nil
            inFlightDeferredKeyFlushToken = nil
            noteEndpointsConvergenceStateChanged()
        }
        return settled
    }

    private func executePendingDeferredKeyOperationsFlush(token: UUID) async -> Bool {
        defer {
            if inFlightDeferredKeyFlushToken == token {
                inFlightDeferredKeyFlushTask = nil
                inFlightDeferredKeyFlushToken = nil
                noteEndpointsConvergenceStateChanged()
            }
        }
        guard hasLoadedPersistedEndpoints, !pendingDeferredKeyOperations.isEmpty else {
            return hasLoadedPersistedEndpoints
        }
        let opsToFlush = pendingDeferredKeyOperations
        pendingDeferredKeyOperations.removeAll()
        noteEndpointsConvergenceStateChanged()

        return await withOriginMutationLocks(for: opsToFlush.map(\.canonicalOrigin)) {
            var didModifyAnyKey = false
            var hadFailure = false
            var failedOps: [PendingDeferredKeyOperation] = []
            var touchedOrigins: Set<CanonicalOrigin> = []
            var directlyAffectedIDs: Set<UUID> = []

            // Step 1: Partition structurally eligible vs obsolete/shared-blocked deferred ops.
            // Structurally ineligible ops never update maxObservedExplicitSequenceByOrigin.
            var structurallyEligibleOps: [PendingDeferredKeyOperation] = []
            for op in opsToFlush {
                if isDeferredKeyOperationStructurallyEligible(op) {
                    structurallyEligibleOps.append(op)
                } else {
                    resolveDeferredKeychainError(operationID: op.id)
                }
            }

            // Step 2: Collapse each origin to a single winner honoring explicit operationSequence precedence,
            // recording maxObservedExplicitSequenceByOrigin even when a sequenced op is superseded.
            var opsByOrigin: [String: [PendingDeferredKeyOperation]] = [:]
            for op in structurallyEligibleOps {
                opsByOrigin[op.canonicalOrigin.originString, default: []].append(op)
            }
            var winningOps: [PendingDeferredKeyOperation] = []
            for originKey in opsByOrigin.keys.sorted() {
                guard let originOps = opsByOrigin[originKey] else { continue }
                let sortedOps = originOps.sorted { $0.internalOrder < $1.internalOrder }
                var winner: PendingDeferredKeyOperation? = nil
                var maxSeqSeen: UInt64? = maxObservedExplicitSequenceByOrigin[originKey]
                for op in sortedOps {
                    if let seq = op.operationSequence {
                        if let maxSeq = maxSeqSeen, seq < maxSeq {
                            resolveDeferredKeychainError(operationID: op.id)
                            continue
                        }
                        maxSeqSeen = max(maxSeqSeen ?? 0, seq)
                        if isDeferredKeyOperationSuperseded(op) {
                            resolveDeferredKeychainError(operationID: op.id)
                            continue
                        }
                        if let previousWinner = winner {
                            resolveDeferredKeychainError(operationID: previousWinner.id)
                        }
                        winner = op
                    } else {
                        if isDeferredKeyOperationSuperseded(op) {
                            resolveDeferredKeychainError(operationID: op.id)
                            continue
                        }
                        if let previousWinner = winner {
                            resolveDeferredKeychainError(operationID: previousWinner.id)
                        }
                        winner = op
                    }
                }
                if let maxSeqSeen {
                    maxObservedExplicitSequenceByOrigin[originKey] = max(
                        maxObservedExplicitSequenceByOrigin[originKey] ?? 0,
                        maxSeqSeen
                    )
                }
                if let winner {
                    winningOps.append(winner)
                }
            }

            // Step 3: Execute only the surviving single winner per origin.
            for op in winningOps {
                guard isDeferredKeyOperationExecutable(op) else {
                    resolveDeferredKeychainError(operationID: op.id)
                    continue
                }
                let targetOriginKey = op.canonicalOrigin.originString
                let prevSnapshot = await capturePreviousKeySnapshot(for: op.storageURL)
                guard isDeferredKeyOperationExecutable(op) else {
                    resolveDeferredKeychainError(operationID: op.id)
                    continue
                }
                do {
                    if op.trimmedAPIKey.isEmpty {
                        try await backendBuilder.clearAPIKey(for: op.storageURL)
                    } else {
                        let storeSeq = allocateKeychainModeSequence()
                        let updatedMode = try await backendBuilder.storeAPIKey(op.trimmedAPIKey, for: op.storageURL)
                        _ = recordObservedKeychainMode(updatedMode, sequence: storeSeq)
                    }
                    guard isDeferredKeyOperationExecutable(op) else {
                        if let prevSnapshot {
                            await applySingleKeychainRollback(
                                originKey: targetOriginKey, storageURL: op.storageURL,
                                previousKey: prevSnapshot, operationSequence: op.operationSequence, internalOrder: op.internalOrder
                            )
                        }
                        resolveDeferredKeychainError(operationID: op.id)
                        continue
                    }
                    if let prevSnapshot,
                       (self.needsPersistAfterEndpointsLoad || self.endpointMutationVersion != self.lastPersistedEndpointMutationVersion) {
                        pendingKeychainRollbacks.append(PendingKeychainRollback(
                            originKey: targetOriginKey, origin: op.canonicalOrigin, storageURL: op.storageURL,
                            previousKey: prevSnapshot, mutationVersion: endpointMutationVersion,
                            operationSequence: op.operationSequence, internalOrder: op.internalOrder
                        ))
                    }
                    recordOriginKeyOrder(
                        originKey: targetOriginKey,
                        operationSequence: op.operationSequence,
                        internalOrder: op.internalOrder
                    )
                    resolveDeferredKeychainErrorAndSupersededDirectErrors(for: op)
                    didModifyAnyKey = true
                    touchedOrigins.insert(op.canonicalOrigin)
                    directlyAffectedIDs.insert(op.endpointID)
                } catch {
                    hadFailure = true
                    failedOps.append(op)
                    recordKeychainError(
                        originKey: targetOriginKey,
                        kind: .deferredFlush,
                        operationID: op.id,
                        operationSequence: op.operationSequence,
                        internalOrder: op.internalOrder,
                        message: error.localizedDescription
                    )
                }
            }

            if !failedOps.isEmpty {
                pendingDeferredKeyOperations.insert(contentsOf: failedOps, at: 0)
                noteEndpointsConvergenceStateChanged()
            }

            if didModifyAnyKey {
                recordEndpointKeyRevisionsAndInvalidateInjectedBackend(
                    directlyAffectedEndpointIDs: directlyAffectedIDs,
                    affectedOrigins: touchedOrigins,
                    commitKeyOrder: allocateInternalOriginKeyOrder()
                )
                stateVersion &+= 1
            }

            return !hadFailure && pendingDeferredKeyOperations.isEmpty
        }
    }

    private func ensurePersistedEndpointsLoadedIfNeeded(coalesceInFlightLoad: Bool = true) async {
        if !hasLoadedPersistedEndpoints {
            let loadResult: PersistedEndpointsLoadResult
            if coalesceInFlightLoad {
                let loadTask: Task<PersistedEndpointsLoadResult, Never>
                if let existing = inFlightLoadEndpointsTask {
                    loadTask = existing
                } else {
                    let store = configurationStore
                    let created = Task {
                        await store.loadEndpointsResult()
                    }
                    inFlightLoadEndpointsTask = created
                    loadTask = created
                }
                loadResult = await loadTask.value
                if inFlightLoadEndpointsTask == loadTask {
                    inFlightLoadEndpointsTask = nil
                }
            } else {
                let loadTask: Task<PersistedEndpointsLoadResult, Never>
                if let existing = inFlightDirectUpsertLoadEndpointsTask {
                    onCoalescedDirectUpsertLoadForTesting?()
                    loadTask = existing
                } else {
                    let store = configurationStore
                    let created = Task {
                        await store.loadEndpointsResult()
                    }
                    inFlightDirectUpsertLoadEndpointsTask = created
                    loadTask = created
                }
                loadResult = await loadTask.value
                if inFlightDirectUpsertLoadEndpointsTask == loadTask {
                    inFlightDirectUpsertLoadEndpointsTask = nil
                }
            }
            mergePersistedEndpointsIfNeeded(
                loadResult.endpoints,
                loadErrorDescription: loadResult.errorDescription
            )
        }
        let deferredKeysSettled = await flushPendingDeferredKeyOperationsIfNeeded()
        if hasLoadedPersistedEndpoints && deferredKeysSettled && needsPersistAfterEndpointsLoad {
            await persistEndpointsUntilConverged()
        }
        if hasLoadedPersistedEndpoints && deferredKeysSettled && !pendingOrphanOriginCandidates.isEmpty {
            _ = await flushPendingOrphanOriginCleanupIfPersisted()
        }
        self.hasLoadedPersistedConfiguration = self.hasLoadedPersistedEndpoints && self.hasLoadedPersistedSelection
    }

    private func ensurePersistedConfigurationLoadedIfNeeded(coalesceInFlightEndpointsLoad: Bool = true) async {
        await ensurePersistedEndpointsLoadedIfNeeded(coalesceInFlightLoad: coalesceInFlightEndpointsLoad)
        if !hasLoadedPersistedSelection {
            let selectionResult = await configurationStore.loadSavedSelectionResult()
            if !hasLoadedPersistedSelection {
                if let loadError = selectionResult.errorDescription {
                    self.lastSelectionLoadErrorDescription = loadError
                } else {
                    self.lastSelectionLoadErrorDescription = nil
                    if !hasExplicitSelectionMutation && latestSelectionSequence == 0 {
                        if let persisted = selectionResult.selection {
                            self.isFirstLaunchDefault = false
                            self.currentSelection = persisted
                        } else {
                            self.isFirstLaunchDefault = true
                            self.currentSelection = .appleFoundationModels
                        }
                        self.selectionStateVersion &+= 1
                        self.stateVersion &+= 1
                    }
                    self.hasLoadedPersistedSelection = true
                }
            }
        }
        self.hasLoadedPersistedConfiguration = self.hasLoadedPersistedEndpoints && self.hasLoadedPersistedSelection
    }

    private func buildConsistentResolution(
        activeCustomRuleCount: Int,
        readinessController: SystemReadinessController,
        probeAbortToken: AbortToken = .never
    ) async -> ModelSwitchResolution {
        // Concurrent endpoint/selection mutations are finite user actions; yield cooperatively on retry.
        while true {
            let versionBefore = currentResolutionSnapshotVersion()
            let selectionSnapshot = currentSelection
            let isFirstLaunchSnapshot = isFirstLaunchDefault
            let endpointsSnapshot = endpoints
            let keyRevisionsSnapshot = endpointKeyRevisionByID
            let activeOriginKeyRevisionsSnapshot = endpointActiveOriginKeyRevisionByID
            let directInjectedSnapshot = directInjectedBackend
            let resolution = await buildResolution(
                for: selectionSnapshot,
                isFirstLaunchDefault: isFirstLaunchSnapshot,
                endpointsSnapshot: endpointsSnapshot,
                keyRevisionsSnapshot: keyRevisionsSnapshot,
                activeOriginKeyRevisionsSnapshot: activeOriginKeyRevisionsSnapshot,
                controllerStateVersion: versionBefore.stateVersion,
                selectionStateVersion: versionBefore.selectionStateVersion,
                hasLoadedPersistedEndpointsSnapshot: versionBefore.hasLoadedPersistedEndpoints,
                hasLoadedPersistedSelectionSnapshot: versionBefore.hasLoadedPersistedSelection,
                hasExplicitSelectionMutationSnapshot: versionBefore.hasExplicitSelectionMutation,
                hasPendingEndpointsConvergenceSnapshot: versionBefore.hasPendingEndpointsConvergence,
                endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                directInjectedBackendSnapshot: directInjectedSnapshot,
                activeCustomRuleCount: activeCustomRuleCount,
                readinessController: readinessController,
                probeAbortToken: probeAbortToken
            )
            if currentResolutionSnapshotVersion() == versionBefore {
                return resolution
            }
            await Task.yield()
        }
    }

    private func buildConsistentEndpointOutcomeSnapshot(
        targetEndpointID: UUID?,
        activeCustomRuleCount: Int,
        readinessController: SystemReadinessController,
        coordinatorSelection: SavedModelSelection?,
        coordinatorAdoptedState: CoordinatorAdoptedModelState?
    ) async -> EndpointOutcomeSnapshot {
        // Concurrent endpoint/selection mutations are finite user actions; yield cooperatively on retry.
        while true {
            let versionBefore = currentResolutionSnapshotVersion()
            let selectionSnapshot = currentSelection
            let isFirstLaunchSnapshot = isFirstLaunchDefault
            let endpointsSnapshot = endpoints
            let keyRevisionsSnapshot = endpointKeyRevisionByID
            let activeOriginKeyRevisionsSnapshot = endpointActiveOriginKeyRevisionByID
            let clearedOrphanOriginSeqsSnapshot = lastClearedOrphanOriginSequenceByOrigin
            let directInjectedSnapshot = directInjectedBackend

            var (localities, localitySeqs) = await readinessController.classifyOllamaEndpointsWithSequences(in: endpointsSnapshot)
            if currentResolutionSnapshotVersion() != versionBefore {
                await Task.yield()
                continue
            }

            let currentActiveEndpoint: EndpointConfiguration?
            let currentActiveKeyRevision: UInt64
            let currentActiveLocality: OllamaLocalityStatus?
            if case .configuredEndpoint(let activeID) = selectionSnapshot {
                currentActiveEndpoint = endpointsSnapshot.first(where: { $0.id == activeID })
                currentActiveKeyRevision = activeOriginKeyRevisionsSnapshot[activeID, default: 0]
                currentActiveLocality = localities[activeID]
            } else {
                currentActiveEndpoint = nil
                currentActiveKeyRevision = 0
                currentActiveLocality = nil
            }

            let selectionDrifted = (coordinatorAdoptedState?.selection ?? coordinatorSelection)
                .map { $0 != selectionSnapshot } ?? false
            let activeEndpointDrifted = coordinatorAdoptedState
                .map { $0.activeEndpoint != currentActiveEndpoint } ?? false
            let activeKeyDrifted = coordinatorAdoptedState
                .map { $0.activeEndpointKeyRevision != currentActiveKeyRevision } ?? false
            let activeLocalityDrifted = coordinatorAdoptedState
                .map { $0.activeOllamaLocality != currentActiveLocality } ?? false
            let firstLaunchDrifted = coordinatorAdoptedState
                .map { $0.isFirstLaunchDefault != isFirstLaunchSnapshot } ?? false
            let directInjectionDrifted = coordinatorAdoptedState
                .map { $0.directInjectedBackendToken != directInjectedSnapshot?.token } ?? false
            let targetMatchesSelection = targetEndpointID
                .map { selectionSnapshot == .configuredEndpoint(endpointID: $0) } ?? false
            let shouldBuildActiveResolution = targetMatchesSelection
                || selectionDrifted
                || activeEndpointDrifted
                || activeKeyDrifted
                || activeLocalityDrifted
                || firstLaunchDrifted
                || directInjectionDrifted

            let activeResolution: ModelSwitchResolution?
            let mode: KeychainPersistenceMode
            let modeSeq: UInt64
            if shouldBuildActiveResolution {
                let resolved = await buildResolution(
                    for: selectionSnapshot,
                    isFirstLaunchDefault: isFirstLaunchSnapshot,
                    endpointsSnapshot: endpointsSnapshot,
                    keyRevisionsSnapshot: keyRevisionsSnapshot,
                    activeOriginKeyRevisionsSnapshot: activeOriginKeyRevisionsSnapshot,
                    controllerStateVersion: versionBefore.stateVersion,
                    selectionStateVersion: versionBefore.selectionStateVersion,
                    hasLoadedPersistedEndpointsSnapshot: versionBefore.hasLoadedPersistedEndpoints,
                    hasLoadedPersistedSelectionSnapshot: versionBefore.hasLoadedPersistedSelection,
                    hasExplicitSelectionMutationSnapshot: versionBefore.hasExplicitSelectionMutation,
                    hasPendingEndpointsConvergenceSnapshot: versionBefore.hasPendingEndpointsConvergence,
                    endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence,
                    precomputedLocalities: localities,
                    precomputedLocalitySequences: localitySeqs,
                    directInjectedBackendSnapshot: directInjectedSnapshot,
                    activeCustomRuleCount: activeCustomRuleCount,
                    readinessController: readinessController
                )
                activeResolution = resolved
                localities = resolved.ollamaLocalityStatuses
                localitySeqs = resolved.ollamaLocalityObservationSequences
                mode = resolved.keychainPersistenceMode
                modeSeq = resolved.keychainModeObservationSequence
            } else {
                activeResolution = nil
                let observed = await observeCurrentKeychainMode()
                mode = observed.mode
                modeSeq = observed.sequence
            }

            if currentResolutionSnapshotVersion() == versionBefore {
                return EndpointOutcomeSnapshot(
                    controllerStateVersion: versionBefore.stateVersion,
                    selectionStateVersion: versionBefore.selectionStateVersion,
                    endpoints: endpointsSnapshot,
                    keyRevisions: keyRevisionsSnapshot,
                    activeOriginKeyRevisions: activeOriginKeyRevisionsSnapshot,
                    lastClearedOrphanOriginSequenceByOrigin: clearedOrphanOriginSeqsSnapshot,
                    localities: localities,
                    localityObservationSequences: localitySeqs,
                    keychainPersistenceMode: mode,
                    keychainModeObservationSequence: modeSeq,
                    activeResolution: activeResolution,
                    hasLoadedPersistedEndpoints: versionBefore.hasLoadedPersistedEndpoints,
                    hasLoadedPersistedSelection: versionBefore.hasLoadedPersistedSelection,
                    hasExplicitSelectionMutation: versionBefore.hasExplicitSelectionMutation,
                    hasPendingEndpointsConvergence: versionBefore.hasPendingEndpointsConvergence,
                    endpointsConvergenceSequence: versionBefore.endpointsConvergenceSequence
                )
            }
            await Task.yield()
        }
    }

    private func buildResolution(
        for selection: SavedModelSelection,
        isFirstLaunchDefault: Bool,
        endpointsSnapshot: [EndpointConfiguration],
        keyRevisionsSnapshot: [UUID: UInt64],
        activeOriginKeyRevisionsSnapshot: [UUID: UInt64],
        controllerStateVersion: UInt64,
        selectionStateVersion: UInt64,
        hasLoadedPersistedEndpointsSnapshot: Bool,
        hasLoadedPersistedSelectionSnapshot: Bool,
        hasExplicitSelectionMutationSnapshot: Bool,
        hasPendingEndpointsConvergenceSnapshot: Bool,
        endpointsConvergenceSequence: UInt64,
        precomputedLocalities: [UUID: OllamaLocalityStatus]? = nil,
        precomputedLocalitySequences: [UUID: UInt64]? = nil,
        directInjectedBackendSnapshot: (token: UUID, backend: any ModelBackend, injectedAtKeyOrder: UInt64)? = nil,
        activeCustomRuleCount: Int,
        readinessController: SystemReadinessController,
        probeAbortToken: AbortToken = .never
    ) async -> ModelSwitchResolution {
        var localities: [UUID: OllamaLocalityStatus]
        var localitySeqs: [UUID: UInt64]
        if let precomputedLocalities, let precomputedLocalitySequences {
            localities = precomputedLocalities
            localitySeqs = precomputedLocalitySequences
        } else {
            let classified = await readinessController.classifyOllamaEndpointsWithSequences(in: endpointsSnapshot)
            localities = classified.statuses
            localitySeqs = classified.sequences
        }

        let selectedOllamaEndpoint: EndpointConfiguration? = {
            guard case .configuredEndpoint(let endpointID) = selection,
                  let endpoint = endpointsSnapshot.first(where: { $0.id == endpointID }),
                  endpoint.preset == .ollama else {
                return nil
            }
            return endpoint
        }()

        let builtBackend: BuiltModelBackend
        let resolvedDirectInjectionToken: UUID?
        let builderClassifySeq: UInt64?
        if let injected = directInjectedBackendSnapshot,
           Self.backendMatchesSelection(backend: injected.backend, selection: selection) {
            builtBackend = BuiltModelBackend(
                backend: injected.backend,
                classifiedOllamaLocality: nil,
                classifiedOllamaRoute: nil
            )
            resolvedDirectInjectionToken = injected.token
            builderClassifySeq = nil
        } else {
            builderClassifySeq = (selectedOllamaEndpoint != nil)
                ? readinessController.allocateLocalityObservationSequence()
                : nil
            builtBackend = await makeBackendResultFailClosed(for: selection, endpoints: endpointsSnapshot)
            resolvedDirectInjectionToken = nil
        }
        let resolvedBackend = builtBackend.backend
        if let endpoint = selectedOllamaEndpoint,
           let syncBackend = resolvedBackend as? any OllamaLocalitySynchronizing {
            let expectedRoute = OllamaRouteDescriptor(endpoint: endpoint)
            if resolvedDirectInjectionToken == nil,
               let freshLocality = builtBackend.classifiedOllamaLocality,
               builtBackend.classifiedOllamaRoute == expectedRoute {
                let seq = builderClassifySeq ?? readinessController.allocateLocalityObservationSequence()
                let matched = await syncBackend.synchronizeOllamaLocalityStatus(
                    freshLocality,
                    expectedRoute: expectedRoute,
                    observationSequence: seq
                )
                if matched {
                    localities[endpoint.id] = freshLocality
                    localitySeqs[endpoint.id] = seq
                }
            } else if let locality = localities[endpoint.id] {
                _ = await syncBackend.synchronizeOllamaLocalityStatus(
                    locality,
                    expectedRoute: expectedRoute,
                    observationSequence: localitySeqs[endpoint.id] ?? 0
                )
            }
        }
        let backendOllamaRoute = await (resolvedBackend as? any OllamaLocalitySynchronizing)?.ollamaRouteDescriptor()
        let (effectiveReadiness, activeGate) = await readinessController.evaluateBackendReadiness(
            backend: resolvedBackend,
            selection: selection,
            endpoints: endpointsSnapshot,
            ollamaLocalityStatuses: localities,
            ollamaLocalityObservationSequences: localitySeqs,
            probeAbortToken: probeAbortToken
        )
        if let activeGate, activeGate.isFreshLocalityObservation {
            localities[activeGate.endpointID] = activeGate.localityStatus
            if let gateSeq = activeGate.localityObservationSequence {
                localitySeqs[activeGate.endpointID] = gateSeq
            }
        }
        // Query provenance after readiness/preflight so OpenCode upstream and Vertex ADC disclosure reflect live resolution.
        let rawBadge = await resolvedBackend.provenance(
            activeCustomRuleCount: activeCustomRuleCount,
            imageAttached: false
        )
        var enrichedBadge = readinessController.enrichProvenanceBadge(
            rawBadge,
            selection: selection,
            endpoints: endpointsSnapshot,
            ollamaLocalityStatuses: localities,
            imageAttached: false
        )
        let backendIndependentExternalLocality: OllamaLocalityStatus? = {
            guard let activeGate,
                  activeGate.isBackendIndependentExternalReport,
                  !activeGate.isRouteMismatch,
                  !activeGate.localityStatus.isVerifiedLocal else {
                return nil
            }
            return activeGate.localityStatus
        }()
        let externalWarningLocality: OllamaLocalityStatus? = {
            if case .requiresExternalRouteAcknowledgement(let gateLocality) = effectiveReadiness {
                return gateLocality
            }
            return backendIndependentExternalLocality
        }()
        if let warningLocality = externalWarningLocality {
            enrichedBadge.transmitsExternally = true
            if enrichedBadge.externalHopWarning == nil {
                enrichedBadge.externalHopWarning = warningLocality.badgeLabel
            }
            if enrichedBadge.transmittedModalities.isEmpty {
                var modalities: Set<TransmittedModality> = [
                    .systemPrompt,
                    .userTranscript,
                    .axOcrCandidates
                ]
                if enrichedBadge.activeCustomRuleCount > 0 {
                    modalities.insert(.customInstructions)
                }
                enrichedBadge.transmittedModalities = modalities
            }
            if enrichedBadge.payerLabel == "Local Hardware" {
                enrichedBadge.payerLabel = "User API Key"
            }
            enrichedBadge.formattedSentSummary = ProvenanceBadge.formatSentSummary(
                transmitsExternally: true,
                transmittedModalities: enrichedBadge.transmittedModalities,
                activeCustomRuleCount: enrichedBadge.activeCustomRuleCount
            )
        }
        let (mode, modeSeq) = await observeCurrentKeychainMode()

        return ModelSwitchResolution(
            selection: selection,
            isFirstLaunchDefault: isFirstLaunchDefault,
            endpoints: endpointsSnapshot,
            backend: resolvedBackend,
            provenanceBadge: enrichedBadge,
            rawProvenanceBadge: rawBadge,
            ollamaLocalityStatuses: localities,
            keychainPersistenceMode: mode,
            effectiveReadiness: effectiveReadiness,
            underlyingUnacknowledgedRouteReadiness: activeGate?.underlyingBackendReadiness,
            endpointKeyRevisions: keyRevisionsSnapshot,
            endpointActiveOriginKeyRevisions: activeOriginKeyRevisionsSnapshot,
            controllerStateVersion: controllerStateVersion,
            selectionStateVersion: selectionStateVersion,
            directInjectedBackendToken: resolvedDirectInjectionToken,
            hasLoadedPersistedEndpoints: hasLoadedPersistedEndpointsSnapshot,
            hasLoadedPersistedSelection: hasLoadedPersistedSelectionSnapshot,
            hasExplicitSelectionMutation: hasExplicitSelectionMutationSnapshot,
            hasPendingEndpointsConvergence: hasPendingEndpointsConvergenceSnapshot,
            endpointsConvergenceSequence: endpointsConvergenceSequence,
            ollamaLocalityObservationSequences: localitySeqs,
            keychainModeObservationSequence: modeSeq,
            isOllamaRouteMismatch: activeGate?.isRouteMismatch == true,
            backendOllamaRoute: backendOllamaRoute,
            backendIndependentExternalOllamaLocality: backendIndependentExternalLocality,
            backendReadinessObservationSequence: activeGate?.backendReadinessObservationSequence
        )
    }

    private func makeBackendResultFailClosed(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async -> BuiltModelBackend {
        do {
            return try await backendBuilder.makeBackendResult(for: selection, endpoints: endpoints)
        } catch {
            let matchingEndpoint: EndpointConfiguration?
            if case .configuredEndpoint(let endpointID) = selection {
                matchingEndpoint = endpoints.first(where: { $0.id == endpointID })
            } else {
                matchingEndpoint = nil
            }
            return BuiltModelBackend(
                backend: FailClosedUnavailableModelBackend(
                    selection: selection,
                    endpoint: matchingEndpoint,
                    failure: error
                ),
                classifiedOllamaLocality: nil,
                classifiedOllamaRoute: nil
            )
        }
    }

    private static func originStorageURL(for config: EndpointConfiguration) -> URL? {
        guard config.preset.usesStoredAPIKey else {
            return nil
        }
        let trimmed = config.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = URL(string: trimmed), config.canonicalOrigin != nil {
            return direct
        }
        if let canonical = config.canonicalOrigin {
            return URL(string: canonical.originString)
        }
        return nil
    }
}
