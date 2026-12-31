import CoreGraphics
import Foundation
import ImageIO
import SkydiveCore
import os

/// Offline-testable connection, structured-JSON, vision, and Ollama-locality capability prober
/// (`DESIGN.md` §3.5.2, §3.5.3, §6.4; `M1_PLAN.md` §2.5, §3.2 WS-8).
public struct ConnectionCapabilityProber: ConnectionCapabilityProbing, Sendable {
    public static let defaultRequestTimeoutSeconds: TimeInterval = 5.0

    private static let probeSystemInstruction =
        "You are a capability probe. Respond strictly with a minimal JSON object matching the requested schema."
    private static let probeTextPrompt =
        "Return JSON {\"ok\":true}."
    private static let probeVisionPrompt =
        "Inspect the attached 1x1 test image and return JSON {\"ok\":true}."
    private static let probeStepDecisionSystemInstruction =
        "You are a capability probe. Respond strictly with a minimal StepDecision JSON object with mode \"done\", replyText \"ok\", annotations null, and action null."
    private static let probeStepDecisionUserPrompt =
        "Return StepDecision JSON: {\"mode\":\"done\",\"replyText\":\"ok\",\"annotations\":null,\"action\":null}."
    private static let probeStepDecisionVisionPrompt =
        "Inspect the attached 1x1 test image and return StepDecision JSON: {\"mode\":\"done\",\"replyText\":\"ok\",\"annotations\":null,\"action\":null}."

    private static func isExplicitVisionUnsupportedRejection(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        if lower.range(of: #"\bhttp\s+5\d\d\b"#, options: .regularExpression) != nil {
            return false
        }
        if lower.contains("http 400") || lower.contains("http 415") || lower.contains("http 422") {
            return true
        }
        let transientTokens = [
            "timed out", "timeout", "cannot connect", "connection",
            "nsurlerrordomain", "urlerror", "internal error",
            "service unavailable", "bad gateway", "gateway timeout"
        ]
        if transientTokens.contains(where: { lower.contains($0) }) {
            return false
        }
        let modalityTokens = ["image", "vision", "multimodal", "inline_data", "media_type"]
        let rejectionTokens = ["unsupported", "not support", "does not support", "cannot", "invalid", "unable to process", "modality"]
        return modalityTokens.contains(where: { lower.contains($0) })
            && rejectionTokens.contains(where: { lower.contains($0) })
    }

    private static func formatQuotaDetail(retryAfterSeconds: TimeInterval?) -> String {
        if let clamped = ProviderError.clampedRetryAfterSeconds(retryAfterSeconds) {
            return "Rate or plan quota limit reached. Retry after approximately \(clamped)s."
        }
        return "Rate or plan quota limit reached. Wait for quota reset before retrying."
    }

    private let transport: (any HTTPTransport)?
    private let apiKeyResolver: @Sendable (CanonicalOrigin) async throws -> String?
    private let ollamaClassifier: any OllamaLocalityClassifying
    private let cliBackendFactory: (@Sendable (EndpointConfiguration) -> (any ModelBackend)?)?
    private let providerBackendFactory: (@Sendable (EndpointConfiguration) -> (any ModelBackend)?)?
    private let googleADCClient: GoogleADCAuthClient?
    private let requestTimeoutSeconds: TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private let monotonicNowNs: @Sendable () -> UInt64

    public init(
        transport: (any HTTPTransport)? = nil,
        secretStore: KeychainSecretStore? = nil,
        apiKeyProvider: (@Sendable (CanonicalOrigin) async throws -> String?)? = nil,
        ollamaClassifier: (any OllamaLocalityClassifying)? = nil,
        cliBackendFactory: (@Sendable (EndpointConfiguration) -> (any ModelBackend)?)? = nil,
        providerBackendFactory: (@Sendable (EndpointConfiguration) -> (any ModelBackend)?)? = nil,
        googleADCClient: GoogleADCAuthClient? = nil,
        requestTimeoutSeconds: TimeInterval = ConnectionCapabilityProber.defaultRequestTimeoutSeconds,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            if seconds > 0 {
                try await Task.sleep(for: .seconds(seconds))
            }
        },
        now: @escaping @Sendable () -> Date = { Date() },
        monotonicNowNs: @escaping @Sendable () -> UInt64 = { MonotonicTime.nowNanoseconds() }
    ) {
        self.transport = transport
        self.cliBackendFactory = cliBackendFactory
        self.providerBackendFactory = providerBackendFactory
        self.googleADCClient = googleADCClient
        let timeout = max(0.1, requestTimeoutSeconds)
        self.requestTimeoutSeconds = timeout
        self.sleep = sleep
        self.now = now
        self.monotonicNowNs = monotonicNowNs

        if let apiKeyProvider {
            self.apiKeyResolver = apiKeyProvider
        } else if let secretStore {
            self.apiKeyResolver = { origin in
                try await secretStore.loadAPIKey(for: origin)
            }
        } else {
            self.apiKeyResolver = { _ in nil }
        }

        self.ollamaClassifier = ollamaClassifier ?? OllamaLocalityClassifier(
            transport: transport,
            requestTimeoutSeconds: timeout,
            sleep: sleep,
            now: now
        )
    }

    public func probe(
        configuration: EndpointConfiguration,
        abortToken: AbortToken = .never
    ) async -> ConnectionProbeResult {
        await probe(configuration: configuration, abortToken: abortToken, allowVertexADCCredentialRead: false)
    }

    public func probe(
        configuration: EndpointConfiguration,
        abortToken: AbortToken,
        allowVertexADCCredentialRead: Bool
    ) async -> ConnectionProbeResult {
        let checkedAt = now()
        let startNs = monotonicNowNs()

        if abortToken.isAborted || Task.isCancelled {
            return makeFailedResult(
                endpointID: configuration.id,
                checkedAt: checkedAt,
                startNs: startNs,
                errorDescription: "Connection probe cancelled."
            )
        }

        guard configuration.preset != .appleFoundationModels else {
            return makeFailedResult(
                endpointID: configuration.id,
                checkedAt: checkedAt,
                startNs: startNs,
                errorDescription: "Apple Foundation Models uses on-device readiness probing rather than HTTP probing."
            )
        }

        if configuration.preset.isCLIRuntimePreset {
            let cliBackend: any ModelBackend
            if let injected = cliBackendFactory?(configuration) {
                cliBackend = injected
            } else if configuration.preset == .codexCLI {
                cliBackend = CodexAppServerBackend(configuration: configuration)
            } else {
                cliBackend = ClaudeCodeHostBackend(configuration: configuration)
            }
            let readiness = await cliBackend.probeReadiness()
            if abortToken.isAborted || Task.isCancelled {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
            }
            let caps = await cliBackend.capabilities()
            if abortToken.isAborted || Task.isCancelled {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
            }
            switch readiness {
            case .ready:
                return ConnectionProbeResult(
                    endpointID: configuration.id,
                    checkedAt: checkedAt,
                    reachable: true,
                    httpStatusCode: nil,
                    detectedAcceptsStillImages: caps.acceptsStillImages,
                    detectedStructuredOutput: caps.structuredOutput,
                    ollamaLocality: nil,
                    latencyMs: elapsedMilliseconds(from: startNs),
                    errorDescription: nil
                )
            case .authRequired:
                return makeFailedResult(
                    endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs,
                    errorDescription: "Official CLI sign-in is required in the isolated runtime directory."
                )
            case .quotaOrRateLimited(let retryAfter):
                let detail: String
                if let retryAfter, retryAfter > 0 {
                    detail = "Rate or plan quota limit reached. Retry after approximately \(retryAfter)s."
                } else {
                    detail = "Rate or plan quota limit reached. Wait for quota reset before retrying."
                }
                return makeFailedResult(
                    endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs,
                    errorDescription: detail
                )
            case .unavailable(let reason):
                return makeFailedResult(
                    endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs,
                    errorDescription: "CLI runtime unavailable or failed isolation preflight (\(reason.rawValue))."
                )
            case .networkError(let detail):
                return makeFailedResult(
                    endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs,
                    errorDescription: detail
                )
            case .requiresExternalRouteAcknowledgement:
                return makeFailedResult(
                    endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs,
                    errorDescription: "External route acknowledgement required."
                )
            }
        }

        if configuration.preset == .anthropicAPI
            || configuration.preset == .geminiAPI
            || configuration.preset == .geminiVertexADC
            || configuration.preset == .openCodeCLI {
            if abortToken.isAborted || Task.isCancelled {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
            }
            if configuration.preset == .geminiVertexADC && !allowVertexADCCredentialRead {
                return makeFailedResult(
                    endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs,
                    errorDescription: "Select this Gemini / Vertex AI (ADC) endpoint as the active model before probing so Google ADC is never read while unselected."
                )
            }
            if let validationError = ProviderConfigurationStore.validateEndpointConfiguration(configuration) {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: validationError.localizedDescription)
            }
            let backend: any ModelBackend
            if let injected = providerBackendFactory?(configuration) {
                backend = injected
            } else {
                switch configuration.preset {
                case .anthropicAPI:
                    let keyResolver = apiKeyResolver
                    let timedTransport = transport ?? AnthropicAPIBackend.resolveOrigin(from: configuration).map { Self.makeTimedTransport(pinnedOrigin: $0, timeoutSeconds: requestTimeoutSeconds) }
                    backend = AnthropicAPIBackend(
                        configuration: configuration, speedTier: configuration.modelSpeedTier, transport: timedTransport,
                        apiKeyProvider: {
                            guard let origin = AnthropicAPIBackend.resolveOrigin(from: configuration) else { return nil }
                            return try await keyResolver(origin)
                        },
                        sleep: sleep, now: now
                    )
                case .geminiAPI:
                    let keyResolver = apiKeyResolver
                    let timedTransport = transport ?? GeminiVertexBackend.resolveOrigin(authMode: .aiStudioAPIKey, configuration: configuration).map { Self.makeTimedTransport(pinnedOrigin: $0, timeoutSeconds: requestTimeoutSeconds) }
                    backend = GeminiVertexBackend(
                        configuration: configuration, authMode: .aiStudioAPIKey, speedTier: configuration.modelSpeedTier,
                        transport: timedTransport,
                        apiKeyProvider: {
                            guard let origin = GeminiVertexBackend.resolveOrigin(authMode: .aiStudioAPIKey, configuration: configuration) else { return nil }
                            return try await keyResolver(origin)
                        },
                        sleep: sleep, now: now
                    )
                case .geminiVertexADC:
                    let proj = (configuration.vertexProjectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let loc = (configuration.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let authMode = GeminiAuthMode.vertexAIADC(projectID: proj, location: loc)
                    let timedTransport = transport ?? GeminiVertexBackend.resolveOrigin(authMode: authMode, configuration: configuration).map { Self.makeTimedTransport(pinnedOrigin: $0, timeoutSeconds: requestTimeoutSeconds) }
                    backend = GeminiVertexBackend(
                        configuration: configuration, authMode: authMode, speedTier: configuration.modelSpeedTier,
                        transport: timedTransport, adcClient: googleADCClient, sleep: sleep, now: now
                    )
                case .openCodeCLI:
                    backend = OpenCodeBackend(configuration: configuration, explicitProviderID: configuration.openCodeProviderID, sleep: sleep, now: now)
                default:
                    return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Unsupported provider preset.")
                }
            }
            let readiness: BackendReadiness
            if let abortAware = backend as? any AbortAwareReadinessProbing {
                readiness = await abortAware.probeReadiness(abortToken: abortToken)
            } else {
                readiness = await backend.probeReadiness()
            }
            if abortToken.isAborted || Task.isCancelled {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
            }
            switch readiness {
            case .ready:
                break
            case .authRequired:
                return makeFailedResult(
                    endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs,
                    errorDescription: configuration.preset == .geminiVertexADC
                        ? "Google Application Default Credentials are required for Vertex AI."
                        : "Authentication or API key is required for \(configuration.displayName)."
                )
            case .quotaOrRateLimited(let retryAfter):
                let detail = (retryAfter.map { $0 > 0 } == true)
                    ? "Rate or plan quota limit reached. Retry after approximately \(retryAfter!)s."
                    : "Rate or plan quota limit reached. Wait for quota reset before retrying."
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: detail)
            case .unavailable(let reason):
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Provider runtime unavailable (\(reason.rawValue)).")
            case .networkError(let detail):
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: detail)
            case .requiresExternalRouteAcknowledgement:
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "External route acknowledgement required.")
            }
            let caps = await backend.capabilities()
            if abortToken.isAborted || Task.isCancelled {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
            }
            if configuration.preset == .openCodeCLI {
                let badge = await backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
                if abortToken.isAborted || Task.isCancelled {
                    return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                }
                return ConnectionProbeResult(
                    endpointID: configuration.id, checkedAt: checkedAt, reachable: true, httpStatusCode: nil,
                    detectedAcceptsStillImages: nil, detectedStructuredOutput: caps.structuredOutput,
                    ollamaLocality: nil, latencyMs: elapsedMilliseconds(from: startNs), errorDescription: nil,
                    resolvedProvenanceBadge: badge, vertexADCDisclosure: nil
                )
            }
            // Perform a real minimal 1-turn network probe (and 1x1 PNG vision probe when enabled) for Anthropic, Gemini AI Studio, and Vertex AI ADC.
            let probeReq = DecisionRequest(
                snapshotEpoch: 0,
                payload: PromptPayload(systemContract: Self.probeStepDecisionSystemInstruction, userUtterance: Self.probeStepDecisionUserPrompt),
                activeLanguageCode: "en-US", maxResponseTokens: 128
            )
            do {
                var gotCompletion = false
                for try await event in backend.decide(request: probeReq, abortToken: abortToken) {
                    if case .completed = event { gotCompletion = true }
                }
                if abortToken.isAborted || Task.isCancelled {
                    return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                }
                guard gotCompletion else {
                    return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Endpoint stream ended without a valid StepDecision completion.")
                }
                var detectedVision: Bool? = nil
                if configuration.effectiveAcceptsStillImages {
                    let visionReq = DecisionRequest(
                        snapshotEpoch: 0,
                        payload: PromptPayload(
                            systemContract: Self.probeStepDecisionSystemInstruction,
                            userUtterance: Self.probeStepDecisionVisionPrompt,
                            roiImagePNG: Self.probe1x1PNGData
                        ),
                        activeLanguageCode: "en-US", maxResponseTokens: 128
                    )
                    do {
                        var gotVisionCompletion = false
                        for try await event in backend.decide(request: visionReq, abortToken: abortToken) {
                            if case .completed = event { gotVisionCompletion = true }
                        }
                        if abortToken.isAborted || Task.isCancelled {
                            return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                        }
                        detectedVision = gotVisionCompletion ? true : nil
                    } catch ProviderError.cancelled, is CancellationError {
                        return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                    } catch ProviderError.authRequired {
                        throw ProviderError.authRequired
                    } catch ProviderError.quotaOrRateLimited(let retryAfter) {
                        throw ProviderError.quotaOrRateLimited(retryAfterSeconds: retryAfter)
                    } catch ProviderError.crossOriginRedirectRefused(let fromOrigin, let toOrigin, let statusCode) {
                        throw ProviderError.crossOriginRedirectRefused(fromOrigin: fromOrigin, toOrigin: toOrigin, statusCode: statusCode)
                    } catch ProviderError.networkError(let detail) {
                        if abortToken.isAborted || Task.isCancelled {
                            return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                        }
                        detectedVision = Self.isExplicitVisionUnsupportedRejection(detail) ? false : nil
                    } catch ProviderError.invalidStructuredOutput {
                        if abortToken.isAborted || Task.isCancelled {
                            return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                        }
                        detectedVision = nil
                    } catch {
                        if abortToken.isAborted || Task.isCancelled {
                            return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                        }
                        detectedVision = nil
                    }
                }
                let badge = await backend.provenance(activeCustomRuleCount: 0, imageAttached: detectedVision == true)
                if abortToken.isAborted || Task.isCancelled {
                    return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
                }
                let adcSummary: VertexADCStatusSummary? = (configuration.preset == .geminiVertexADC) ? badge.vertexADCDisclosure : nil
                return ConnectionProbeResult(
                    endpointID: configuration.id, checkedAt: checkedAt, reachable: true, httpStatusCode: 200,
                    detectedAcceptsStillImages: detectedVision, detectedStructuredOutput: caps.structuredOutput,
                    ollamaLocality: nil, latencyMs: elapsedMilliseconds(from: startNs), errorDescription: nil,
                    resolvedProvenanceBadge: badge, vertexADCDisclosure: adcSummary
                )
            } catch ProviderError.cancelled, is CancellationError {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Connection probe cancelled.")
            } catch ProviderError.authRequired {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Authentication rejected (HTTP 401/403) by \(configuration.displayName).")
            } catch ProviderError.quotaOrRateLimited(let retryAfter) {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: Self.formatQuotaDetail(retryAfterSeconds: retryAfter))
            } catch ProviderError.networkError(let detail) {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: detail)
            } catch ProviderError.crossOriginRedirectRefused(let fromOrigin, let toOrigin, let statusCode) {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Cross-origin redirect refused (\(statusCode)): \(fromOrigin) -> \(toOrigin).")
            } catch ProviderError.invalidStructuredOutput(let detail) {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: "Structured output probe failed: \(detail)")
            } catch {
                return makeFailedResult(endpointID: configuration.id, checkedAt: checkedAt, startNs: startNs, errorDescription: String(describing: error))
            }
        }

        if let urlSafetyError = ProviderConfigurationStore.validateEndpointURLString(configuration.baseURLString) {
            return makeFailedResult(
                endpointID: configuration.id,
                checkedAt: checkedAt,
                startNs: startNs,
                errorDescription: urlSafetyError.localizedDescription
            )
        }

        let trimmedURL = configuration.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let baseURL = URL(string: trimmedURL),
              let pinnedOrigin = configuration.canonicalOrigin,
              let endpointURL = OpenAICompatibleBackend.resolveEndpointURL(
                  baseURLString: configuration.baseURLString,
                  apiStyle: configuration.apiStyle
              ) else {
            return makeFailedResult(
                endpointID: configuration.id,
                checkedAt: checkedAt,
                startNs: startNs,
                errorDescription: "Invalid endpoint base URL."
            )
        }

        // Step 1: Fail-closed Ollama locality classification before any inference probe turn.
        var resolvedOllamaLocality: OllamaLocalityStatus? = nil
        if configuration.preset == .ollama
            || LocalRuntimePresets.descriptor(for: configuration.preset)?.requiresOllamaLocalityClassification == true {
            let locality = await ollamaClassifier.classify(
                baseURL: baseURL,
                modelTag: configuration.modelIdentifier
            )
            resolvedOllamaLocality = locality

            if abortToken.isAborted || Task.isCancelled {
                return makeFailedResult(
                    endpointID: configuration.id,
                    checkedAt: checkedAt,
                    startNs: startNs,
                    ollamaLocality: locality,
                    errorDescription: "Connection probe cancelled."
                )
            }

            if !locality.isVerifiedLocal && !configuration.externalRouteAcknowledged {
                return makeFailedResult(
                    endpointID: configuration.id,
                    checkedAt: checkedAt,
                    startNs: startNs,
                    ollamaLocality: locality,
                    errorDescription: "\(locality.badgeLabel): explicit user acknowledgement is required before sending model probe requests."
                )
            }
        }

        let modelID = configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            return makeFailedResult(
                endpointID: configuration.id,
                checkedAt: checkedAt,
                startNs: startNs,
                ollamaLocality: resolvedOllamaLocality,
                errorDescription: "Model identifier is required to probe endpoint capabilities."
            )
        }

        let resolvedKey: String?
        do {
            let raw = try await apiKeyResolver(pinnedOrigin)
            let trimmedKey = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        } catch {
            return makeFailedResult(
                endpointID: configuration.id,
                checkedAt: checkedAt,
                startNs: startNs,
                ollamaLocality: resolvedOllamaLocality,
                errorDescription: "Failed to read stored API key for \(pinnedOrigin.originString)."
            )
        }

        let secrets = resolvedKey.map { [$0] } ?? []
        let baseTransport = transport ?? Self.makeTimedTransport(
            pinnedOrigin: pinnedOrigin,
            timeoutSeconds: requestTimeoutSeconds
        )
        let statusRecorder = StatusRecordingTransport(base: baseTransport)
        let httpClient = OriginPinnedHTTPClient(
            pinnedOrigin: pinnedOrigin,
            transport: statusRecorder,
            sleep: sleep,
            now: now,
            redactedSecrets: secrets
        )

        // Step 2: Structured JSON & reachability probe.
        let structuredOutcome: StructuredProbeOutcome
        do {
            switch configuration.apiStyle {
            case .responses:
                structuredOutcome = try await probeResponsesStructuredOutput(
                    endpointURL: endpointURL,
                    modelID: modelID,
                    structuredOverride: configuration.structuredJSONOverride,
                    bearerToken: resolvedKey,
                    secrets: secrets,
                    httpClient: httpClient,
                    abortToken: abortToken
                )
            case .chatCompletions:
                structuredOutcome = try await probeChatCompletionsStructuredOutput(
                    endpointURL: endpointURL,
                    modelID: modelID,
                    structuredOverride: configuration.structuredJSONOverride,
                    bearerToken: resolvedKey,
                    secrets: secrets,
                    httpClient: httpClient,
                    abortToken: abortToken
                )
            }
        } catch {
            return makeFailedResult(
                endpointID: configuration.id,
                checkedAt: checkedAt,
                startNs: startNs,
                httpStatusCode: statusRecorder.lastStatusCode,
                ollamaLocality: resolvedOllamaLocality,
                errorDescription: Self.formatProbeError(
                    error,
                    lastStatusCode: statusRecorder.lastStatusCode,
                    secrets: secrets
                )
            )
        }

        // Step 3: Vision (still-image) capability probe.
        let detectedVision: Bool
        if configuration.preset == .mlxLM && configuration.visionOverride != true {
            // DESIGN.md §3.5.3: standard mlx_lm.server is text-only; never claim vision support by default.
            detectedVision = false
        } else {
            do {
                detectedVision = try await probeVisionSupport(
                    endpointURL: endpointURL,
                    apiStyle: configuration.apiStyle,
                    modelID: modelID,
                    structuredMode: structuredOutcome.mode,
                    bearerToken: resolvedKey,
                    httpClient: httpClient,
                    abortToken: abortToken
                )
            } catch {
                return makeFailedResult(
                    endpointID: configuration.id,
                    checkedAt: checkedAt,
                    startNs: startNs,
                    httpStatusCode: statusRecorder.lastStatusCode,
                    ollamaLocality: resolvedOllamaLocality,
                    errorDescription: Self.formatProbeError(
                        error,
                        lastStatusCode: statusRecorder.lastStatusCode,
                        secrets: secrets
                    )
                )
            }
        }

        return ConnectionProbeResult(
            endpointID: configuration.id,
            checkedAt: checkedAt,
            reachable: true,
            httpStatusCode: structuredOutcome.statusCode,
            detectedAcceptsStillImages: detectedVision,
            detectedStructuredOutput: structuredOutcome.mode,
            ollamaLocality: resolvedOllamaLocality,
            latencyMs: elapsedMilliseconds(from: startNs),
            errorDescription: nil
        )
    }

    // MARK: - Structured JSON Probes

    private struct StructuredProbeOutcome {
        let statusCode: Int
        let mode: StructuredOutputMode
    }

    private func probeResponsesStructuredOutput(
        endpointURL: URL,
        modelID: String,
        structuredOverride: Bool?,
        bearerToken: String?,
        secrets: [String],
        httpClient: OriginPinnedHTTPClient,
        abortToken: AbortToken
    ) async throws -> StructuredProbeOutcome {
        let modesToTry: [StructuredOutputMode] = (structuredOverride == false)
            ? [.promptValidatedJSON]
            : [.jsonSchema, .promptValidatedJSON]

        var lastRejectionStatus: Int?
        var lastRejectionSnippet = ""

        for (index, candidateMode) in modesToTry.enumerated() {
            let allowFallback = index < (modesToTry.count - 1)
            let bodyData = try Self.makeResponsesProbeBody(
                modelID: modelID,
                prompt: Self.probeTextPrompt,
                imagePNG: nil,
                useStrictJSONSchema: candidateMode == .jsonSchema
            )
            let request = makeJSONPostRequest(url: endpointURL, bodyData: bodyData)
            let response = try await httpClient.send(
                request,
                bearerToken: bearerToken,
                passThroughClientErrors: allowFallback ? [400, 422] : [],
                abortToken: abortToken
            )

            if (200...299).contains(response.statusCode) {
                guard Self.extractValidJSONObjectFromResponsesBody(response.body) != nil else {
                    throw ProviderError.invalidStructuredOutput(
                        "Endpoint returned HTTP \(response.statusCode) with malformed or non-JSON output."
                    )
                }
                return StructuredProbeOutcome(statusCode: response.statusCode, mode: candidateMode)
            }

            lastRejectionStatus = response.statusCode
            lastRejectionSnippet = Self.compactBodySnippet(response.body, secrets: secrets)
        }

        let code = lastRejectionStatus ?? 400
        let suffix = lastRejectionSnippet.isEmpty ? "" : ": \(lastRejectionSnippet)"
        throw ProviderError.networkError("HTTP \(code)\(suffix)")
    }

    private func probeChatCompletionsStructuredOutput(
        endpointURL: URL,
        modelID: String,
        structuredOverride: Bool?,
        bearerToken: String?,
        secrets: [String],
        httpClient: OriginPinnedHTTPClient,
        abortToken: AbortToken
    ) async throws -> StructuredProbeOutcome {
        let modesToTry: [StructuredOutputMode] = (structuredOverride == false)
            ? [.promptValidatedJSON]
            : [.jsonSchema, .toolCallJSON, .promptValidatedJSON]

        var lastRejectionStatus: Int?
        var lastRejectionSnippet = ""

        for (index, candidateMode) in modesToTry.enumerated() {
            let allowFallback = index < (modesToTry.count - 1)
            let bodyData = try Self.makeChatCompletionsProbeBody(
                modelID: modelID,
                prompt: Self.probeTextPrompt,
                imagePNG: nil,
                structuredMode: candidateMode
            )
            let request = makeJSONPostRequest(url: endpointURL, bodyData: bodyData)
            let response = try await httpClient.send(
                request,
                bearerToken: bearerToken,
                passThroughClientErrors: allowFallback ? [400, 422] : [],
                abortToken: abortToken
            )

            if (200...299).contains(response.statusCode) {
                guard Self.extractValidJSONObjectFromChatCompletionsBody(response.body) != nil else {
                    throw ProviderError.invalidStructuredOutput(
                        "Endpoint returned HTTP \(response.statusCode) with malformed or non-JSON output."
                    )
                }
                return StructuredProbeOutcome(statusCode: response.statusCode, mode: candidateMode)
            }

            lastRejectionStatus = response.statusCode
            lastRejectionSnippet = Self.compactBodySnippet(response.body, secrets: secrets)
        }

        let code = lastRejectionStatus ?? 400
        let suffix = lastRejectionSnippet.isEmpty ? "" : ": \(lastRejectionSnippet)"
        throw ProviderError.networkError("HTTP \(code)\(suffix)")
    }

    // MARK: - Vision Probe

    private func probeVisionSupport(
        endpointURL: URL,
        apiStyle: OpenAIAPIStyle,
        modelID: String,
        structuredMode: StructuredOutputMode,
        bearerToken: String?,
        httpClient: OriginPinnedHTTPClient,
        abortToken: AbortToken
    ) async throws -> Bool {
        let imageBytes = Self.probe1x1PNGData
        let bodyData: Data
        switch apiStyle {
        case .responses:
            bodyData = try Self.makeResponsesProbeBody(
                modelID: modelID,
                prompt: Self.probeVisionPrompt,
                imagePNG: imageBytes,
                useStrictJSONSchema: structuredMode == .jsonSchema
            )
        case .chatCompletions:
            bodyData = try Self.makeChatCompletionsProbeBody(
                modelID: modelID,
                prompt: Self.probeVisionPrompt,
                imagePNG: imageBytes,
                structuredMode: structuredMode
            )
        }

        let request = makeJSONPostRequest(url: endpointURL, bodyData: bodyData)
        // Non-auth modality rejections (400/404/415/422/500/501) indicate vision is unsupported on this model,
        // while 401/403, 429, cross-origin 3xx redirects, and transport errors still throw and fail closed.
        let response = try await httpClient.send(
            request,
            bearerToken: bearerToken,
            passThroughClientErrors: [400, 404, 415, 422, 500, 501],
            abortToken: abortToken
        )

        guard (200...299).contains(response.statusCode) else {
            return false
        }

        switch apiStyle {
        case .responses:
            return Self.extractValidJSONObjectFromResponsesBody(response.body) != nil
        case .chatCompletions:
            return Self.extractValidJSONObjectFromChatCompletionsBody(response.body) != nil
        }
    }

    // MARK: - Request Builders & Response Validators

    private func makeJSONPostRequest(url: URL, bodyData: Data) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData
        return request
    }

    private static func probeAckSchema() -> [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "ok": ["type": "boolean"]
            ],
            "required": ["ok"]
        ]
    }

    private static func makeResponsesProbeBody(
        modelID: String,
        prompt: String,
        imagePNG: Data?,
        useStrictJSONSchema: Bool
    ) throws -> Data {
        var contentItems: [[String: Any]] = [
            [
                "type": "input_text",
                "text": prompt
            ]
        ]
        if let imagePNG, !imagePNG.isEmpty {
            contentItems.append([
                "type": "input_image",
                "image_url": "data:image/png;base64,\(imagePNG.base64EncodedString())"
            ])
        }

        let textFormat: [String: Any] = useStrictJSONSchema
            ? [
                "type": "json_schema",
                "name": "skydive_capability_probe",
                "strict": true,
                "schema": probeAckSchema()
            ]
            : [
                "type": "json_object"
            ]

        let body: [String: Any] = [
            "model": modelID,
            "store": false,
            "stream": false,
            "max_output_tokens": 64,
            "instructions": probeSystemInstruction,
            "input": [
                [
                    "role": "user",
                    "content": contentItems
                ]
            ],
            "text": [
                "format": textFormat
            ]
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func makeChatCompletionsProbeBody(
        modelID: String,
        prompt: String,
        imagePNG: Data?,
        structuredMode: StructuredOutputMode
    ) throws -> Data {
        let userContent: Any
        if let imagePNG, !imagePNG.isEmpty {
            userContent = [
                [
                    "type": "text",
                    "text": prompt
                ],
                [
                    "type": "image_url",
                    "image_url": [
                        "url": "data:image/png;base64,\(imagePNG.base64EncodedString())"
                    ]
                ]
            ]
        } else {
            userContent = prompt
        }

        var body: [String: Any] = [
            "model": modelID,
            "stream": false,
            "max_tokens": 64,
            "messages": [
                [
                    "role": "system",
                    "content": probeSystemInstruction
                ],
                [
                    "role": "user",
                    "content": userContent
                ]
            ]
        ]

        switch structuredMode {
        case .jsonSchema, .generable:
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": [
                    "name": "skydive_capability_probe",
                    "strict": true,
                    "schema": probeAckSchema()
                ]
            ]
        case .toolCallJSON:
            body["tools"] = [
                [
                    "type": "function",
                    "function": [
                        "name": "report_capability_probe",
                        "description": "Acknowledge capability probe.",
                        "strict": true,
                        "parameters": probeAckSchema()
                    ]
                ]
            ]
            body["tool_choice"] = [
                "type": "function",
                "function": [
                    "name": "report_capability_probe"
                ]
            ]
        case .promptValidatedJSON:
            break
        }

        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func extractValidJSONObjectFromResponsesBody(_ body: Data) -> [String: Any]? {
        guard !body.isEmpty else {
            return nil
        }

        if let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            if root["error"] != nil && !(root["error"] is NSNull) {
                return nil
            }
            let responseDict = (root["response"] as? [String: Any]) ?? root
            if responseDict["error"] != nil && !(responseDict["error"] is NSNull) {
                return nil
            }
            if let outputText = responseDict["output_text"] as? String,
               let parsed = parseJSONDictionaryString(outputText) {
                return parsed
            }
            if let outputItems = responseDict["output"] as? [[String: Any]] {
                var accumulated = ""
                for item in outputItems {
                    if let args = item["arguments"] as? String,
                       let parsed = parseJSONDictionaryString(args) {
                        return parsed
                    }
                    if let contentList = item["content"] as? [[String: Any]] {
                        for content in contentList {
                            if let text = content["text"] as? String {
                                accumulated.append(text)
                            }
                        }
                    }
                }
                if let parsed = parseJSONDictionaryString(accumulated) {
                    return parsed
                }
            }
            return nil
        }

        // Also support SSE `data:` payloads if an endpoint streams regardless of `stream: false`.
        guard let rawText = String(data: body, encoding: .utf8) else {
            return nil
        }
        var accumulated = ""
        for eventPayload in extractSSEDataPayloads(from: rawText) where eventPayload != "[DONE]" {
            guard let eventData = eventPayload.data(using: .utf8),
                  let eventObj = (try? JSONSerialization.jsonObject(with: eventData)) as? [String: Any] else {
                continue
            }
            if eventObj["error"] != nil && !(eventObj["error"] is NSNull) {
                return nil
            }
            let eventType = eventObj["type"] as? String
            if eventType == "response.failed" || eventType == "error" {
                return nil
            }
            if (eventType == "response.output_text.delta" || eventType == "response.function_call_arguments.delta"),
               let delta = eventObj["delta"] as? String {
                accumulated.append(delta)
            } else if eventType == "response.output_text.done",
                      let full = eventObj["text"] as? String,
                      accumulated.isEmpty {
                accumulated = full
            }
        }
        return parseJSONDictionaryString(accumulated)
    }

    private static func extractValidJSONObjectFromChatCompletionsBody(_ body: Data) -> [String: Any]? {
        guard !body.isEmpty else {
            return nil
        }

        if let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            if root["error"] != nil && !(root["error"] is NSNull) {
                return nil
            }
            guard let choices = root["choices"] as? [[String: Any]],
                  let firstChoice = choices.first else {
                return nil
            }
            if let message = firstChoice["message"] as? [String: Any] {
                if let toolCalls = message["tool_calls"] as? [[String: Any]],
                   let firstTool = toolCalls.first,
                   let fn = firstTool["function"] as? [String: Any],
                   let args = fn["arguments"] as? String,
                   let parsed = parseJSONDictionaryString(args) {
                    return parsed
                }
                if let content = message["content"] as? String,
                   let parsed = parseJSONDictionaryString(content) {
                    return parsed
                }
            }
            return nil
        }

        guard let rawText = String(data: body, encoding: .utf8) else {
            return nil
        }
        var accumulated = ""
        for eventPayload in extractSSEDataPayloads(from: rawText) where eventPayload != "[DONE]" {
            guard let eventData = eventPayload.data(using: .utf8),
                  let eventObj = (try? JSONSerialization.jsonObject(with: eventData)) as? [String: Any] else {
                continue
            }
            if eventObj["error"] != nil && !(eventObj["error"] is NSNull) {
                return nil
            }
            guard let choices = eventObj["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let delta = first["delta"] as? [String: Any] else {
                continue
            }
            if let contentDelta = delta["content"] as? String {
                accumulated.append(contentDelta)
            }
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for call in toolCalls {
                    if let fn = call["function"] as? [String: Any],
                       let argDelta = fn["arguments"] as? String {
                        accumulated.append(argDelta)
                    }
                }
            }
        }
        return parseJSONDictionaryString(accumulated)
    }

    private static func parseJSONDictionaryString(_ rawString: String) -> [String: Any]? {
        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            var lines = trimmed.components(separatedBy: .newlines)
            if !lines.isEmpty, lines.first?.hasPrefix("```") == true {
                lines.removeFirst()
            }
            if !lines.isEmpty, lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
                lines.removeLast()
            }
            trimmed = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let jsonObj = try? JSONSerialization.jsonObject(with: data),
              let dict = jsonObj as? [String: Any] else {
            return nil
        }
        return dict
    }

    private static func extractSSEDataPayloads(from rawSSE: String) -> [String] {
        var payloads: [String] = []
        var currentLines: [String] = []
        for line in rawSSE.components(separatedBy: .newlines) {
            let cleaned = line.hasSuffix("\r") ? String(line.dropLast()) : line
            if cleaned.isEmpty {
                if !currentLines.isEmpty {
                    payloads.append(currentLines.joined(separator: "\n"))
                    currentLines.removeAll()
                }
                continue
            }
            if cleaned.hasPrefix("data:") {
                var value = String(cleaned.dropFirst(5))
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }
                currentLines.append(value)
            }
        }
        if !currentLines.isEmpty {
            payloads.append(currentLines.joined(separator: "\n"))
        }
        return payloads
    }

    // MARK: - In-Memory 1x1 PNG Generator & Formatting Helpers

    static let probe1x1PNGData: Data = {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            context.setFillColor(red: 0.22, green: 0.85, blue: 0.96, alpha: 1.0)
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            if let cgImage = context.makeImage() {
                let mutableData = NSMutableData()
                if let destination = CGImageDestinationCreateWithData(
                    mutableData as CFMutableData,
                    "public.png" as CFString,
                    1,
                    nil
                ) {
                    CGImageDestinationAddImage(destination, cgImage, nil)
                    if CGImageDestinationFinalize(destination), mutableData.length > 0 {
                        return mutableData as Data
                    }
                }
            }
        }
        // Fallback valid 1x1 RGB PNG bytes if CoreGraphics context creation ever fails.
        return Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82
        ])
    }()

    private func elapsedMilliseconds(from startNs: UInt64) -> Int {
        let endNs = monotonicNowNs()
        let deltaNs = (endNs >= startNs) ? (endNs - startNs) : 0
        return Int(deltaNs / 1_000_000)
    }

    private func makeFailedResult(
        endpointID: UUID,
        checkedAt: Date,
        startNs: UInt64,
        httpStatusCode: Int? = nil,
        ollamaLocality: OllamaLocalityStatus? = nil,
        errorDescription: String
    ) -> ConnectionProbeResult {
        ConnectionProbeResult(
            endpointID: endpointID,
            checkedAt: checkedAt,
            reachable: false,
            httpStatusCode: httpStatusCode,
            detectedAcceptsStillImages: nil,
            detectedStructuredOutput: nil,
            ollamaLocality: ollamaLocality,
            latencyMs: elapsedMilliseconds(from: startNs),
            errorDescription: errorDescription
        )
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

    private static func compactBodySnippet(_ body: Data, secrets: [String]) -> String {
        guard !body.isEmpty,
              let raw = String(data: body.prefix(512), encoding: .utf8) else {
            return ""
        }
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return OriginPinnedHTTPClient.redactCredentials(in: collapsed, secrets: secrets)
    }

    private static func formatProbeError(
        _ error: any Error,
        lastStatusCode: Int?,
        secrets: [String]
    ) -> String {
        if let providerError = error as? ProviderError {
            switch providerError {
            case .authRequired:
                if let code = lastStatusCode {
                    return "Authentication required or rejected (HTTP \(code))."
                }
                return "Authentication required or rejected."
            case .quotaOrRateLimited:
                if let code = lastStatusCode {
                    return "Rate or plan quota limit reached (HTTP \(code))."
                }
                return "Rate or plan quota limit reached."
            case .crossOriginRedirectRefused(let fromOrigin, let toOrigin, let statusCode):
                return "Refused cross-origin HTTP \(statusCode) redirect from \(fromOrigin) to \(toOrigin)."
            case .networkError(let detail):
                return OriginPinnedHTTPClient.redactCredentials(in: detail, secrets: secrets)
            case .invalidStructuredOutput(let detail):
                return OriginPinnedHTTPClient.redactCredentials(in: detail, secrets: secrets)
            case .modelUnavailable(let reason):
                return "Model unavailable (\(reason.rawValue))."
            case .cancelled:
                return "Connection probe cancelled."
            }
        }
        return OriginPinnedHTTPClient.redactCredentials(
            in: String(describing: error),
            secrets: secrets
        )
    }
}

private final class StatusRecordingTransport: HTTPTransport, Sendable {
    private let base: any HTTPTransport
    private let recordedStatus: OSAllocatedUnfairLock<Int?>

    init(base: any HTTPTransport) {
        self.base = base
        self.recordedStatus = OSAllocatedUnfairLock(initialState: nil)
    }

    var lastStatusCode: Int? {
        recordedStatus.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let response = try await base.send(request)
        recordedStatus.withLock { $0 = response.statusCode }
        return response
    }

    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        let response = try await base.stream(request)
        recordedStatus.withLock { $0 = response.statusCode }
        return response
    }
}
