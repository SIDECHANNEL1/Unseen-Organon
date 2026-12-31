import Foundation
import SkydiveCore

/// Production `AvailabilityProviding` implementation backed strictly by on-device `SystemLanguageModel.default`.
public struct SystemAppleFMAvailabilityProvider: AvailabilityProviding, Sendable {
    public init() {}

    public func currentAppleFMAvailability() -> Result<Int?, ModelUnavailableReason> {
        SystemLanguageModelDriver().currentAvailability()
    }
}

/// Builds live `ModelBackend` instances from explicit user model selections and endpoint configurations
/// (`DESIGN.md` §3.5.1–§3.5.3, §6.3, §6.4; `M1_PLAN.md` §2.5, §3.2 WS-8; `M1_DECISIONS.md` #4).
///
/// Invariants:
/// - Zero silent fallback: `.appleFoundationModels` always instantiates `AppleFMBackend` (never substituting
///   `LM Studio` or any local/cloud endpoint when `SystemLanguageModel` reports `modelNotReady`).
/// - Unknown or unresolvable endpoint selections fail closed with `ProviderError.modelUnavailable(.runtimeMissingOrInvalid)`.
/// - Ollama endpoints are classified via `OllamaLocalityClassifying` before backend construction so unacknowledged
///   cloud/unverified routes remain blocked fail-closed by `OpenAICompatibleBackend`.
public struct LiveModelBackendBuilder: ModelBackendBuilding, Sendable {
    private let secretStore: KeychainSecretStore
    private let transport: (any HTTPTransport)?
    private let ollamaClassifier: any OllamaLocalityClassifying
    private let appleFMFactory: @Sendable () -> any ModelBackend
    private let cliBinaryVerifier: any CLIBinaryVerifying
    private let cliSubprocessLauncher: any CLISubprocessLaunching
    private let cliDirectories: CLIIsolatedRuntimeDirectories
    private let codexBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)?
    private let claudeBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)?
    private let anthropicBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)?
    private let geminiBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)?
    private let openCodeBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)?
    private let googleADCClient: GoogleADCAuthClient?
    private let openCodeBinaryVerifier: any OpenCodeBinaryVerifying
    private let openCodeLoopbackOwnershipVerifier: any OpenCodeLoopbackOwnershipVerifying
    private let openCodeDirectories: OpenCodeIsolatedDirectories
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    public init(
        secretStore: KeychainSecretStore = KeychainSecretStore(),
        transport: (any HTTPTransport)? = nil,
        ollamaClassifier: (any OllamaLocalityClassifying)? = nil,
        availabilityProvider: (any AvailabilityProviding)? = nil,
        appleFMDriver: (any AppleFMRuntimeDriving)? = nil,
        cliBinaryVerifier: any CLIBinaryVerifying = CLIBinarySignatureVerifier(),
        cliSubprocessLauncher: any CLISubprocessLaunching = FoundationCLISubprocessLauncher(),
        cliDirectories: CLIIsolatedRuntimeDirectories = .default,
        codexBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)? = nil,
        claudeBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)? = nil,
        anthropicBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)? = nil,
        geminiBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)? = nil,
        openCodeBackendFactory: (@Sendable (EndpointConfiguration) -> any ModelBackend)? = nil,
        googleADCClient: GoogleADCAuthClient? = nil,
        openCodeBinaryVerifier: any OpenCodeBinaryVerifying = CLIBinarySignatureVerifier(),
        openCodeLoopbackOwnershipVerifier: any OpenCodeLoopbackOwnershipVerifying = DarwinLoopbackPortOwnershipVerifier(),
        openCodeDirectories: OpenCodeIsolatedDirectories = .default,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            if seconds > 0 {
                try await Task.sleep(for: .seconds(seconds))
            }
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.secretStore = secretStore
        self.transport = transport
        self.ollamaClassifier = ollamaClassifier ?? OllamaLocalityClassifier(
            transport: transport,
            sleep: sleep,
            now: now
        )
        self.cliBinaryVerifier = cliBinaryVerifier
        self.cliSubprocessLauncher = cliSubprocessLauncher
        self.cliDirectories = cliDirectories
        self.codexBackendFactory = codexBackendFactory
        self.claudeBackendFactory = claudeBackendFactory
        self.anthropicBackendFactory = anthropicBackendFactory
        self.geminiBackendFactory = geminiBackendFactory
        self.openCodeBackendFactory = openCodeBackendFactory
        self.googleADCClient = googleADCClient
        self.openCodeBinaryVerifier = openCodeBinaryVerifier
        self.openCodeLoopbackOwnershipVerifier = openCodeLoopbackOwnershipVerifier
        self.openCodeDirectories = openCodeDirectories
        self.sleep = sleep
        self.now = now

        if let appleFMDriver {
            self.appleFMFactory = {
                AppleFMBackend(driver: appleFMDriver)
            }
        } else if let availabilityProvider {
            self.appleFMFactory = {
                AppleFMBackend(availabilityProvider: availabilityProvider)
            }
        } else {
            self.appleFMFactory = {
                AppleFMBackend()
            }
        }
    }

    public func makeBackend(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> any ModelBackend {
        try await makeBackendResult(for: selection, endpoints: endpoints).backend
    }

    public func makeBackendResult(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> BuiltModelBackend {
        switch selection {
        case .appleFoundationModels:
            return BuiltModelBackend(
                backend: appleFMFactory(),
                classifiedOllamaLocality: nil,
                classifiedOllamaRoute: nil
            )

        case .configuredEndpoint(let endpointID):
            guard let configuration = endpoints.first(where: { $0.id == endpointID }) else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }

            guard configuration.preset != .appleFoundationModels else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }

            if configuration.preset == .codexCLI {
                let backend = codexBackendFactory?(configuration) ?? CodexAppServerBackend(
                    configuration: configuration,
                    binaryVerifier: cliBinaryVerifier,
                    launcher: cliSubprocessLauncher,
                    directories: cliDirectories
                )
                return BuiltModelBackend(backend: backend, classifiedOllamaLocality: nil, classifiedOllamaRoute: nil)
            }

            if configuration.preset == .claudeCodeCLI {
                let backend = claudeBackendFactory?(configuration) ?? ClaudeCodeHostBackend(
                    configuration: configuration,
                    binaryVerifier: cliBinaryVerifier,
                    launcher: cliSubprocessLauncher,
                    directories: cliDirectories
                )
                return BuiltModelBackend(backend: backend, classifiedOllamaLocality: nil, classifiedOllamaRoute: nil)
            }

            if configuration.preset == .openCodeCLI {
                let backend = openCodeBackendFactory?(configuration) ?? OpenCodeBackend(
                    configuration: configuration,
                    explicitProviderID: configuration.openCodeProviderID,
                    binaryVerifier: openCodeBinaryVerifier,
                    loopbackOwnershipVerifier: openCodeLoopbackOwnershipVerifier,
                    launcher: cliSubprocessLauncher,
                    directories: openCodeDirectories,
                    sleep: sleep,
                    now: now
                )
                return BuiltModelBackend(backend: backend, classifiedOllamaLocality: nil, classifiedOllamaRoute: nil)
            }

            let trimmedURL = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedURL.isEmpty,
               let urlValidationError = ProviderConfigurationStore.validateEndpointURLString(trimmedURL) {
                switch urlValidationError {
                case .credentialsProhibitedInConfiguration(let detail):
                    throw ProviderError.networkError("Credentials in endpoint URL are prohibited: \(detail)")
                default:
                    break
                }
            }

            if configuration.preset == .anthropicAPI {
                guard ProviderConfigurationStore.validateEndpointConfiguration(configuration) == nil else {
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }
                let backend = anthropicBackendFactory?(configuration) ?? AnthropicAPIBackend(
                    configuration: configuration,
                    secretStore: secretStore,
                    speedTier: configuration.modelSpeedTier,
                    transport: transport,
                    sleep: sleep,
                    now: now
                )
                return BuiltModelBackend(backend: backend, classifiedOllamaLocality: nil, classifiedOllamaRoute: nil)
            }

            if configuration.preset == .geminiAPI {
                guard ProviderConfigurationStore.validateEndpointConfiguration(configuration) == nil else {
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }
                let backend = geminiBackendFactory?(configuration) ?? GeminiVertexBackend(
                    configuration: configuration,
                    authMode: .aiStudioAPIKey,
                    secretStore: secretStore,
                    speedTier: configuration.modelSpeedTier,
                    transport: transport,
                    sleep: sleep,
                    now: now
                )
                return BuiltModelBackend(backend: backend, classifiedOllamaLocality: nil, classifiedOllamaRoute: nil)
            }

            if configuration.preset == .geminiVertexADC {
                let proj = (configuration.vertexProjectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let loc = (configuration.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let authMode = GeminiAuthMode.vertexAIADC(projectID: proj, location: loc)
                guard !proj.isEmpty, !loc.isEmpty,
                      ProviderConfigurationStore.validateEndpointConfiguration(configuration) == nil,
                      GeminiVertexBackend.isValidVertexProjectID(proj),
                      GeminiVertexBackend.resolveOrigin(authMode: authMode, configuration: configuration) != nil else {
                    throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
                }
                let backend = geminiBackendFactory?(configuration) ?? GeminiVertexBackend(
                    configuration: configuration,
                    authMode: authMode,
                    secretStore: secretStore,
                    speedTier: configuration.modelSpeedTier,
                    transport: transport,
                    adcClient: googleADCClient,
                    sleep: sleep,
                    now: now
                )
                return BuiltModelBackend(backend: backend, classifiedOllamaLocality: nil, classifiedOllamaRoute: nil)
            }

            let ollamaLocality = await LocalRuntimePresets.classifyLocalityIfRequired(
                for: configuration,
                using: ollamaClassifier
            )

            let requiresAPIKey: Bool
            if let origin = configuration.canonicalOrigin {
                requiresAPIKey = !LocalRuntimePresets.isLoopbackOrigin(origin)
            } else {
                requiresAPIKey = false
            }

            let backend = OpenAICompatibleBackend(
                configuration: configuration,
                secretStore: secretStore,
                transport: transport,
                requiresAPIKey: requiresAPIKey,
                ollamaLocalityStatus: ollamaLocality,
                sleep: sleep,
                now: now
            )
            return BuiltModelBackend(
                backend: backend,
                classifiedOllamaLocality: ollamaLocality,
                classifiedOllamaRoute: configuration.preset == .ollama
                    ? OllamaRouteDescriptor(endpoint: configuration)
                    : nil
            )
        }
    }

    /// Convenience helper resolving the persisted selection from `store` (defaulting to `.appleFoundationModels`
    /// only on first launch when `loadSavedSelection()` returns `nil`, with zero silent fallback).
    public func makeBackend(
        from store: any ProviderConfigurationStoring
    ) async throws -> any ModelBackend {
        let selection = await store.loadSavedSelection() ?? .appleFoundationModels
        let endpoints = await store.loadEndpoints()
        return try await makeBackend(for: selection, endpoints: endpoints)
    }

    @discardableResult
    public func storeAPIKey(
        _ apiKey: String?,
        for originURL: URL
    ) async throws -> KeychainPersistenceMode {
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

    /// Reconciles an endpoint edit (`previous` -> `updated`), clearing the old canonical origin's stored
    /// Keychain secret whenever `(scheme, host, effectivePort)` changed and never migrating keys across origins.
    @discardableResult
    public func reconcileEndpointEdit(
        previous: EndpointConfiguration,
        updated: EndpointConfiguration,
        otherEndpoints: [EndpointConfiguration] = []
    ) async throws -> Bool {
        try await secretStore.reconcileEndpointEdit(
            previous: previous,
            updated: updated,
            otherEndpoints: otherEndpoints
        )
    }
}
