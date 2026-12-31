import Foundation
import Security
import SkydiveCore
@testable import SkydiveProviders
import XCTest
import os

final class LocalRuntimePresetsTests: XCTestCase {
    func testPassivePresetDefinitionsNeverAutoSelectOrPromoteAsAppleFMFallback() async {
        XCTAssertEqual(LocalRuntimePresets.all.map(\.preset), [.lmStudio, .ollama, .mlxLM])

        for descriptor in LocalRuntimePresets.all {
            XCTAssertFalse(
                descriptor.isAutoSelectedOnFirstLaunch,
                "\(descriptor.shortName) must never be auto-selected on first launch"
            )
            XCTAssertFalse(
                descriptor.isPromotedAsAppleFMFallback,
                "\(descriptor.shortName) must never be promoted as an Apple FM fallback"
            )
            XCTAssertFalse(descriptor.requiresAPIKey)
            XCTAssertEqual(descriptor.canonicalOrigin.scheme, "http")
            XCTAssertEqual(descriptor.canonicalOrigin.host, "127.0.0.1")
        }

        // LM Studio preset honesty
        let lmStudio = LocalRuntimePresets.lmStudio
        XCTAssertEqual(lmStudio.defaultBaseURLString, "http://127.0.0.1:1234/v1")
        XCTAssertEqual(lmStudio.canonicalOrigin, CanonicalOrigin(scheme: "http", host: "127.0.0.1", port: 1234))
        XCTAssertTrue(lmStudio.acceptsStillImagesByDefault)
        XCTAssertTrue(lmStudio.defaultCapabilities.acceptsStillImages)
        XCTAssertTrue(lmStudio.supportsOptionalLocalAPIToken)
        XCTAssertEqual(Set(lmStudio.supportedAPIStyles), Set([.responses, .chatCompletions]))
        XCTAssertFalse(lmStudio.requiresOllamaLocalityClassification)

        let lmStudioProvenance = lmStudio.defaultProvenance(activeCustomRuleCount: 0, imageAttached: true)
        XCTAssertEqual(lmStudioProvenance.brainLabel, "LM Studio -> 127.0.0.1:1234")
        XCTAssertEqual(lmStudioProvenance.payerLabel, "Local Hardware")
        XCTAssertFalse(lmStudioProvenance.transmitsExternally)
        XCTAssertEqual(lmStudioProvenance.formattedSentSummary, "0 bytes external")
        XCTAssertTrue(lmStudioProvenance.transmittedModalities.contains(.stillImageROI))

        // MLX LM preset honesty: acceptsStillImages == false + HF external download notice
        let mlx = LocalRuntimePresets.mlxLM
        XCTAssertEqual(mlx.defaultBaseURLString, "http://127.0.0.1:8080")
        XCTAssertEqual(mlx.canonicalOrigin, CanonicalOrigin(scheme: "http", host: "127.0.0.1", port: 8080))
        XCTAssertFalse(mlx.acceptsStillImagesByDefault)
        XCTAssertFalse(mlx.defaultCapabilities.acceptsStillImages)
        XCTAssertEqual(mlx.supportedAPIStyles, [.chatCompletions])
        XCTAssertNotNil(mlx.inlineAdvisoryNotice)
        XCTAssertTrue(mlx.inlineAdvisoryNotice?.contains("Hugging Face") == true)

        let mlxConfig = mlx.makeEndpointConfiguration(modelIdentifier: "mlx-community/Qwen2.5-7B-Instruct-4bit")
        XCTAssertFalse(mlxConfig.effectiveAcceptsStillImages)
        let mlxProvenance = mlx.defaultProvenance(activeCustomRuleCount: 0, imageAttached: true)
        XCTAssertEqual(mlxProvenance.brainLabel, "MLX LM -> 127.0.0.1:8080")
        XCTAssertFalse(mlxProvenance.transmitsExternally)
        XCTAssertEqual(mlxProvenance.formattedSentSummary, "0 bytes external")
        XCTAssertFalse(mlxProvenance.transmittedModalities.contains(.stillImageROI))

        // Ollama preset honesty: requires locality classification & fails closed until verified local
        let ollama = LocalRuntimePresets.ollama
        XCTAssertEqual(ollama.defaultBaseURLString, "http://127.0.0.1:11434/v1")
        XCTAssertTrue(ollama.requiresOllamaLocalityClassification)
        XCTAssertTrue(ollama.ignoresDummyAPIKeyLocally)

        let unverifiedOllamaProvenance = ollama.defaultProvenance(ollamaLocalityStatus: nil)
        XCTAssertTrue(unverifiedOllamaProvenance.transmitsExternally)
        XCTAssertEqual(unverifiedOllamaProvenance.externalHopWarning, "External: Unverified Ollama Route")

        let verifiedOllamaProvenance = ollama.defaultProvenance(
            ollamaLocalityStatus: .verifiedLocal(digest: "sha256:abcdef123456")
        )
        XCTAssertFalse(verifiedOllamaProvenance.transmitsExternally)
        XCTAssertNil(verifiedOllamaProvenance.externalHopWarning)
        XCTAssertEqual(verifiedOllamaProvenance.formattedSentSummary, "0 bytes external")

        // Classifier hook only invokes classifier for Ollama, returning nil for LM Studio & MLX LM.
        let stubClassifier = StubOllamaClassifier(fixedStatus: .verifiedLocal(digest: "sha256:deadbeef"))
        let lmHookResult = await LocalRuntimePresets.classifyLocalityIfRequired(
            for: lmStudio.makeEndpointConfiguration(modelIdentifier: "local-vlm"),
            using: stubClassifier
        )
        let mlxHookResult = await LocalRuntimePresets.classifyLocalityIfRequired(
            for: mlxConfig,
            using: stubClassifier
        )
        let ollamaHookResult = await LocalRuntimePresets.classifyLocalityIfRequired(
            for: ollama.makeEndpointConfiguration(modelIdentifier: "qwen2.5-vl:7b"),
            using: stubClassifier
        )
        XCTAssertNil(lmHookResult)
        XCTAssertNil(mlxHookResult)
        XCTAssertEqual(ollamaHookResult, .verifiedLocal(digest: "sha256:deadbeef"))
        XCTAssertEqual(stubClassifier.invocationCount, 1)

        XCTAssertNil(LocalRuntimePresets.descriptor(for: .appleFoundationModels))
        XCTAssertNil(LocalRuntimePresets.descriptor(for: .openAICompatibleCustom))
    }

    func testConnectionCapabilityProberDetectsStructuredJSONAndVisionOfflineAcrossPresets() async throws {
        // 1. LM Studio over /v1/responses supporting strict json_schema and input_image
        let lmConfig = LocalRuntimePresets.lmStudio.makeEndpointConfiguration(
            modelIdentifier: "qwen2.5-vl-7b-instruct",
            apiStyle: .responses
        )
        let lmTransport = ScriptedProbeTransport { request in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:1234/v1/responses")
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["store"] as? Bool, false)
            let resp = """
            { "output_text": "{\\"ok\\":true}" }
            """
            return HTTPResponseData(statusCode: 200, body: Data(resp.utf8), url: request.url)
        }
        let lmProber = ConnectionCapabilityProber(transport: lmTransport)
        let lmResult = await lmProber.probe(configuration: lmConfig)
        XCTAssertTrue(lmResult.reachable)
        XCTAssertEqual(lmResult.httpStatusCode, 200)
        XCTAssertEqual(lmResult.detectedStructuredOutput, .jsonSchema)
        XCTAssertEqual(lmResult.detectedAcceptsStillImages, true)
        XCTAssertNil(lmResult.ollamaLocality)
        XCTAssertNil(lmResult.errorDescription)
        XCTAssertEqual(lmTransport.requests.count, 2) // 1 structured JSON probe + 1 vision probe

        // 2. Chat Completions endpoint rejecting json_schema (400), accepting single-tool JSON, and rejecting vision (400)
        let customConfig = EndpointConfiguration(
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "text-tool-model"
        )
        let fallbackTransport = ScriptedProbeTransport { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-probe-secret")
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            if json["response_format"] != nil {
                return HTTPResponseData(
                    statusCode: 400,
                    body: Data("{\"error\":{\"message\":\"json_schema unsupported\"}}".utf8),
                    url: request.url
                )
            }
            if let messages = json["messages"] as? [[String: Any]],
               let userMsg = messages.last,
               userMsg["content"] is [[String: Any]] {
                return HTTPResponseData(
                    statusCode: 400,
                    body: Data("{\"error\":{\"message\":\"image_url unsupported\"}}".utf8),
                    url: request.url
                )
            }
            let toolResp = """
            {
              "choices": [
                {
                  "message": {
                    "role": "assistant",
                    "tool_calls": [
                      {
                        "id": "call_1",
                        "type": "function",
                        "function": {
                          "name": "report_capability_probe",
                          "arguments": "{\\"ok\\":true}"
                        }
                      }
                    ]
                  }
                }
              ]
            }
            """
            return HTTPResponseData(statusCode: 200, body: Data(toolResp.utf8), url: request.url)
        }
        let fallbackProber = ConnectionCapabilityProber(
            transport: fallbackTransport,
            apiKeyProvider: { _ in "sk-probe-secret" }
        )
        let fallbackResult = await fallbackProber.probe(configuration: customConfig)
        XCTAssertTrue(fallbackResult.reachable)
        XCTAssertEqual(fallbackResult.detectedStructuredOutput, .toolCallJSON)
        XCTAssertEqual(fallbackResult.detectedAcceptsStillImages, false)
        XCTAssertNil(fallbackResult.errorDescription)

        // 3. MLX LM preset reports detectedAcceptsStillImages == false without sending a vision request by default
        let mlxConfig = LocalRuntimePresets.mlxLM.makeEndpointConfiguration(
            modelIdentifier: "mlx-community/Llama-3.2-3B-Instruct-4bit"
        )
        let mlxTransport = ScriptedProbeTransport { request in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8080/v1/chat/completions")
            let resp = """
            { "choices": [{ "message": { "content": "{\\"ok\\":true}" } }] }
            """
            return HTTPResponseData(statusCode: 200, body: Data(resp.utf8), url: request.url)
        }
        let mlxResult = await ConnectionCapabilityProber(transport: mlxTransport).probe(configuration: mlxConfig)
        XCTAssertTrue(mlxResult.reachable)
        XCTAssertEqual(mlxResult.detectedStructuredOutput, .jsonSchema)
        XCTAssertEqual(mlxResult.detectedAcceptsStillImages, false)
        XCTAssertEqual(mlxTransport.requests.count, 1)

        // 4. Ollama unacknowledged cloud tag is blocked BEFORE any /v1/chat/completions probe turn is sent
        let ollamaCloudConfig = LocalRuntimePresets.ollama.makeEndpointConfiguration(
            modelIdentifier: "glm-4.6:cloud",
            externalRouteAcknowledged: false
        )
        let zeroInferenceTransport = ScriptedProbeTransport { request in
            XCTFail("Must not send HTTP inference probe to unacknowledged Ollama cloud tag: \(request)")
            return HTTPResponseData(statusCode: 500)
        }
        let ollamaCloudResult = await ConnectionCapabilityProber(transport: zeroInferenceTransport).probe(
            configuration: ollamaCloudConfig
        )
        XCTAssertFalse(ollamaCloudResult.reachable)
        XCTAssertEqual(
            ollamaCloudResult.ollamaLocality,
            .externalOllamaCloud(reason: "Model tag 'glm-4.6:cloud' designates an Ollama Cloud route.")
        )
        XCTAssertNil(ollamaCloudResult.detectedStructuredOutput)
        XCTAssertNil(ollamaCloudResult.detectedAcceptsStillImages)
        XCTAssertTrue(zeroInferenceTransport.requests.isEmpty)
    }

    func testConnectionCapabilityProberFailsClosedOnAuthRedirectNonJSONAndCancellation() async {
        let baseConfig = EndpointConfiguration(
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "gpt-test"
        )

        // HTTP 401 with secret redaction check
        let secret = "sk-ultra-sensitive-token-999"
        let authTransport = ScriptedProbeTransport { request in
            HTTPResponseData(
                statusCode: 401,
                body: Data("{\"error\":\"invalid key \(secret)\"}".utf8),
                url: request.url
            )
        }
        let authResult = await ConnectionCapabilityProber(
            transport: authTransport,
            apiKeyProvider: { _ in secret }
        ).probe(configuration: baseConfig)
        XCTAssertFalse(authResult.reachable)
        XCTAssertEqual(authResult.httpStatusCode, 401)
        XCTAssertNil(authResult.detectedStructuredOutput)
        XCTAssertFalse(authResult.errorDescription?.contains(secret) == true)

        // Cross-origin 302 redirect refused
        let redirectTransport = ScriptedProbeTransport { request in
            HTTPResponseData(
                statusCode: 302,
                headers: ["Location": "https://attacker.example.net/v1/chat/completions"],
                body: Data(),
                url: request.url
            )
        }
        let redirectResult = await ConnectionCapabilityProber(transport: redirectTransport).probe(
            configuration: baseConfig
        )
        XCTAssertFalse(redirectResult.reachable)
        XCTAssertEqual(redirectResult.httpStatusCode, 302)
        XCTAssertTrue(redirectResult.errorDescription?.contains("cross-origin") == true)

        // HTTP 200 returning non-JSON HTML portal fails closed
        let htmlTransport = ScriptedProbeTransport { request in
            let nonJSON = """
            { "choices": [{ "message": { "content": "Hello, I am plain prose without JSON!" } }] }
            """
            return HTTPResponseData(statusCode: 200, body: Data(nonJSON.utf8), url: request.url)
        }
        let htmlResult = await ConnectionCapabilityProber(transport: htmlTransport).probe(
            configuration: baseConfig
        )
        XCTAssertFalse(htmlResult.reachable)
        XCTAssertEqual(htmlResult.httpStatusCode, 200)
        XCTAssertNil(htmlResult.detectedStructuredOutput)
        XCTAssertNil(htmlResult.detectedAcceptsStillImages)
        XCTAssertNotNil(htmlResult.errorDescription)

        // Pre-aborted token cancels before network
        let cancelledResult = await ConnectionCapabilityProber(transport: htmlTransport).probe(
            configuration: baseConfig,
            abortToken: .preAborted
        )
        XCTAssertFalse(cancelledResult.reachable)
        XCTAssertEqual(cancelledResult.errorDescription, "Connection probe cancelled.")
    }

    func testLiveModelBackendBuilderNeverSubstitutesLMStudioWhenAppleFMIsModelNotReady() async throws {
        let keychainMock = EphemeralTestKeychainClient(forcedStatus: -34018)
        let secretStore = KeychainSecretStore(client: keychainMock)
        let unavailableFM = FixedAvailabilityProvider(result: .failure(.modelNotReady))

        let lmEndpoint = LocalRuntimePresets.lmStudio.makeEndpointConfiguration(
            modelIdentifier: "some-loaded-lm-studio-model"
        )
        let builder = LiveModelBackendBuilder(
            secretStore: secretStore,
            availabilityProvider: unavailableFM
        )

        // Even when LM Studio is present in `endpoints` and Apple FM is `modelNotReady`,
        // selecting `.appleFoundationModels` MUST return `AppleFMBackend` and fail closed to `.unavailable(.modelNotReady)`.
        let fmBackend = try await builder.makeBackend(
            for: .appleFoundationModels,
            endpoints: [lmEndpoint]
        )
        XCTAssertEqual(fmBackend.id, .appleFoundationModels)
        let fmReadiness = await fmBackend.probeReadiness()
        XCTAssertEqual(fmReadiness, .unavailable(.modelNotReady))
        let fmProvenance = await fmBackend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(fmProvenance.brainLabel, "Apple FM -> This Mac")

        // Unknown endpoint ID fails closed without falling back to LM Studio or Apple FM.
        do {
            _ = try await builder.makeBackend(
                for: .configuredEndpoint(endpointID: UUID()),
                endpoints: [lmEndpoint]
            )
            XCTFail("Expected unknown endpointID to throw .modelUnavailable(.runtimeMissingOrInvalid)")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .modelUnavailable(.runtimeMissingOrInvalid))
        }

        // Explicit user selection of a cloud endpoint wires KeychainSecretStore (including -34018 disclosure).
        let cloudID = UUID()
        let cloudURL = try XCTUnwrap(URL(string: "https://api.example.com/v1"))
        let cloudConfig = EndpointConfiguration(
            id: cloudID,
            displayName: "OpenCode Low-Cost",
            preset: .openAICompatibleCustom,
            baseURLString: cloudURL.absoluteString,
            apiStyle: .chatCompletions,
            modelIdentifier: "cheap-model-v1"
        )

        let unauthedCloudBackend = try await builder.makeBackend(
            for: .configuredEndpoint(endpointID: cloudID),
            endpoints: [cloudConfig]
        )
        let unauthedReadiness = await unauthedCloudBackend.probeReadiness()
        XCTAssertEqual(unauthedReadiness, .authRequired)

        let mode = try await builder.storeAPIKey("sk-live-key", for: cloudURL)
        XCTAssertEqual(mode, .sessionEphemeralFallback(reason: "errSecMissingEntitlement (-34018)"))
        let currentMode = await builder.currentKeychainMode()
        XCTAssertEqual(currentMode, .sessionEphemeralFallback(reason: "errSecMissingEntitlement (-34018)"))

        let authedReadiness = await unauthedCloudBackend.probeReadiness()
        XCTAssertEqual(authedReadiness, .ready)

        try await builder.clearAPIKey(for: cloudURL)
        let clearedReadiness = await unauthedCloudBackend.probeReadiness()
        XCTAssertEqual(clearedReadiness, .authRequired)
    }
}

// MARK: - Deterministic Offline Test Doubles

private final class StubOllamaClassifier: OllamaLocalityClassifying, Sendable {
    private let fixedStatus: OllamaLocalityStatus
    private let countLock: OSAllocatedUnfairLock<Int>

    init(fixedStatus: OllamaLocalityStatus) {
        self.fixedStatus = fixedStatus
        self.countLock = OSAllocatedUnfairLock(initialState: 0)
    }

    var invocationCount: Int {
        countLock.withLock { $0 }
    }

    func classify(baseURL: URL, modelTag: String) async -> OllamaLocalityStatus {
        countLock.withLock { $0 += 1 }
        return fixedStatus
    }
}

private struct FixedAvailabilityProvider: AvailabilityProviding, Sendable {
    let result: Result<Int?, ModelUnavailableReason>

    func currentAppleFMAvailability() -> Result<Int?, ModelUnavailableReason> {
        result
    }
}

private final class ScriptedProbeTransport: HTTPTransport, Sendable {
    private let handler: @Sendable (URLRequest) async throws -> HTTPResponseData
    private let recorded: OSAllocatedUnfairLock<[URLRequest]>

    init(handler: @escaping @Sendable (URLRequest) async throws -> HTTPResponseData) {
        self.handler = handler
        self.recorded = OSAllocatedUnfairLock(initialState: [])
    }

    var requests: [URLRequest] {
        recorded.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        recorded.withLock { $0.append(request) }
        return try await handler(request)
    }
}

private final class EphemeralTestKeychainClient: KeychainClient, Sendable {
    let forcedStatus: OSStatus

    init(forcedStatus: OSStatus) {
        self.forcedStatus = forcedStatus
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        forcedStatus
    }

    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        forcedStatus
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        forcedStatus
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        forcedStatus
    }
}
