import Darwin
import Foundation
import os
@testable import SkydiveCore
@testable import SkydiveProviders
import XCTest

private final class M4bMockTransport: HTTPTransport, Sendable {
    private let lock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let sendHandler: @Sendable (URLRequest) async throws -> HTTPResponseData
    private let streamHandler: @Sendable (URLRequest) async throws -> HTTPByteStreamResponse

    init(
        sendHandler: @escaping @Sendable (URLRequest) async throws -> HTTPResponseData = { req in
            HTTPResponseData(statusCode: 200, headers: [:], body: Data(), url: req.url)
        },
        streamHandler: @escaping @Sendable (URLRequest) async throws -> HTTPByteStreamResponse = { req in
            HTTPByteStreamResponse(statusCode: 200, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.finish() })
        }
    ) {
        self.sendHandler = sendHandler
        self.streamHandler = streamHandler
    }

    var recordedRequests: [URLRequest] { lock.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        lock.withLock { $0.append(request) }
        return try await sendHandler(request)
    }

    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        lock.withLock { $0.append(request) }
        return try await streamHandler(request)
    }
}

private actor StubOpenCodeProbeBackend: ModelBackend {
    nonisolated let id: BackendID
    nonisolated let latencyClass: BackendLatencyClass = .classCOfficialCLIRuntime
    func probeReadiness() async -> BackendReadiness { .ready }
    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(acceptsStillImages: true, structuredOutput: .promptValidatedJSON, supportsStreaming: false, tokenCounter: .calibratedHeuristic, allowsConcurrentTurns: false)
    }
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        ProvenanceBadge(
            brainLabel: "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1",
            payerLabel: "OpenCode / Upstream Account (OpenAI)",
            transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
            transmitsExternally: true,
            activeCustomRuleCount: activeCustomRuleCount
        )
    }
    func countTokens(for payload: PromptPayload) async -> Int { 0 }
    nonisolated func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func cancelActiveTurn() async {}
    init(id: BackendID) { self.id = id }
}

final class M4bProviderWiringTests: XCTestCase {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-m4b-wiring-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private static func makeAnthropicOKStream(url: URL?) throws -> HTTPByteStreamResponse {
        let json = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: json, options: .fragmentsAllowed), encoding: .utf8)!
        let frames = [
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10}}}\n\n",
            "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n",
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(esc)}}\n\n",
            "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":5}}\n\n",
            "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
        ]
        return HTTPByteStreamResponse(statusCode: 200, headers: [:], url: url, chunks: AsyncThrowingStream { c in
            for f in frames { c.yield(Data(f.utf8)) }; c.finish()
        })
    }

    private static func makeGeminiOKStream(url: URL?) throws -> HTTPByteStreamResponse {
        let json = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: json, options: .fragmentsAllowed), encoding: .utf8)!
        let line = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n"
        return HTTPByteStreamResponse(statusCode: 200, headers: [:], url: url, chunks: AsyncThrowingStream { c in
            c.yield(Data(line.utf8)); c.finish()
        })
    }

    func testConfigurationStoreRoundTripLegacyDecodeAndValidationForM4bPresets() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProviderConfigurationStore(fileURL: dir.appendingPathComponent("provider-configuration.json"))

        let anthropic = EndpointConfiguration(displayName: "Claude API", preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", apiStyle: .chatCompletions, modelIdentifier: "claude-sonnet-4-6", modelSpeedTier: .fastest)
        let gemini = EndpointConfiguration(displayName: "Gemini API", preset: .geminiAPI, baseURLString: "https://generativelanguage.googleapis.com", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", modelSpeedTier: .standard)
        let vertex = EndpointConfiguration(displayName: "Vertex AI", preset: .geminiVertexADC, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash", modelSpeedTier: .fastest, vertexProjectID: "my-gcp-project", vertexLocation: "us-central1")
        let openCode = EndpointConfiguration(displayName: "OpenCode", preset: .openCodeCLI, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: "gpt-4.1", openCodeProviderID: "openai")

        try await store.saveEndpoints([anthropic, gemini, vertex, openCode])
        let reloaded = await store.loadEndpoints()
        XCTAssertEqual(reloaded, [anthropic, gemini, vertex, openCode])

        // Reject invalid Vertex projectIDs in BOTH store validation and builder (R1 P2-1)
        let builder = LiveModelBackendBuilder()
        for badProj in ["", "bad/project", "has space", "sk-ant-leaked-secret"] {
            var badVertex = vertex; badVertex.vertexProjectID = badProj
            XCTAssertNotNil(ProviderConfigurationStore.validateEndpointConfiguration(badVertex), "Expected store rejection for '\(badProj)'")
            do {
                _ = try await builder.makeBackend(for: .configuredEndpoint(endpointID: badVertex.id), endpoints: [badVertex])
                XCTFail("Expected builder rejection for '\(badProj)'")
            } catch let err as ProviderError {
                XCTAssertEqual(err, .modelUnavailable(.runtimeMissingOrInvalid))
            }
        }
        var badOpenCodeURL = openCode; badOpenCodeURL.baseURLString = "http://127.0.0.1:4096"
        XCTAssertNotNil(ProviderConfigurationStore.validateEndpointConfiguration(badOpenCodeURL))
        var badOpenCodeProv = openCode; badOpenCodeProv.openCodeProviderID = "bad provider"
        XCTAssertNotNil(ProviderConfigurationStore.validateEndpointConfiguration(badOpenCodeProv))

        // Backward-compatible decode of legacy JSON omitting M4b fields
        let legacyID = UUID()
        let legacyJSON = """
        {"schemaVersion":1,"savedSelection":null,"endpoints":[{"id":"\(legacyID.uuidString)","displayName":"Legacy Local","preset":"lmStudio","baseURLString":"http://127.0.0.1:1234/v1","apiStyle":"chatCompletions","modelIdentifier":"local-model","externalRouteAcknowledged":false}]}
        """
        let legacyURL = dir.appendingPathComponent("legacy.json")
        let data = Data(legacyJSON.utf8)
        let fd = Darwin.open(legacyURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        XCTAssertGreaterThanOrEqual(fd, 0)
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        _ = Darwin.close(fd)
        let decoded = await ProviderConfigurationStore(fileURL: legacyURL).loadEndpoints()
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].id, legacyID)
        XCTAssertEqual(decoded[0].modelSpeedTier, .standard)
        XCTAssertNil(decoded[0].vertexProjectID)
        XCTAssertNil(decoded[0].vertexLocation)
        XCTAssertNil(decoded[0].openCodeProviderID)
    }

    func testRealConnectionCapabilityProberPerformsLiveHTTPChecksAbortAndVertexADCSelectionGate() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let adcURL = dir.appendingPathComponent("adc.json")
        let adcJSON: [String: Any] = [
            "type": "authorized_user", "client_id": "cid-1", "client_secret": "csec-1",
            "refresh_token": "rt-1", "quota_project_id": "quota-1", "account": "dev@example.com"
        ]
        try JSONSerialization.data(withJSONObject: adcJSON).write(to: adcURL)
        _ = Darwin.chmod(adcURL.path, 0o600)

        let anthropic = EndpointConfiguration(preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", modelIdentifier: "claude-sonnet-4-6", modelSpeedTier: .fastest)
        let gemini = EndpointConfiguration(preset: .geminiAPI, baseURLString: "https://generativelanguage.googleapis.com", modelIdentifier: "gemini-2.5-flash")
        let vertex = EndpointConfiguration(preset: .geminiVertexADC, baseURLString: "", modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let openCode = EndpointConfiguration(preset: .openCodeCLI, baseURLString: "", modelIdentifier: "gpt-4.1", openCodeProviderID: "openai")

        // 1. Anthropic real HTTP 200 (text + 1x1 PNG vision) / 401 / network error / pre-aborted / vision-off / vision-400
        let aOK = M4bMockTransport(streamHandler: { req in try Self.makeAnthropicOKStream(url: req.url) })
        let aOKRes = await ConnectionCapabilityProber(transport: aOK, apiKeyProvider: { _ in "sk-ant-ok" }).probe(configuration: anthropic)
        XCTAssertTrue(aOKRes.reachable)
        XCTAssertEqual(aOKRes.httpStatusCode, 200)
        XCTAssertEqual(aOKRes.detectedAcceptsStillImages, true)
        XCTAssertEqual(aOK.recordedRequests.count, 2)
        let anthropicProbeBody = String(data: aOK.recordedRequests[0].httpBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(anthropicProbeBody.contains("StepDecision"))
        XCTAssertTrue(anthropicProbeBody.contains("done"))
        XCTAssertFalse(anthropicProbeBody.contains("{\\\"ok\\\":true}"))
        let anthropicVisionBody = (String(data: aOK.recordedRequests[1].httpBody ?? Data(), encoding: .utf8) ?? "").replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(anthropicVisionBody.contains("image/png"))

        var aNoVision = anthropic; aNoVision.visionOverride = false
        let aNoVisTrans = M4bMockTransport(streamHandler: { req in try Self.makeAnthropicOKStream(url: req.url) })
        let aNoVisRes = await ConnectionCapabilityProber(transport: aNoVisTrans, apiKeyProvider: { _ in "sk-ant-ok" }).probe(configuration: aNoVision)
        XCTAssertTrue(aNoVisRes.reachable)
        XCTAssertNil(aNoVisRes.detectedAcceptsStillImages)
        XCTAssertEqual(aNoVisTrans.recordedRequests.count, 1)

        let aVisIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
        let aVisFail = M4bMockTransport(streamHandler: { req in
            let n = aVisIdx.withLock { $0 += 1; return $0 }
            if n == 2 { return HTTPByteStreamResponse(statusCode: 400, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.finish() }) }
            return try Self.makeAnthropicOKStream(url: req.url)
        })
        let aVisFailRes = await ConnectionCapabilityProber(transport: aVisFail, apiKeyProvider: { _ in "sk-ant-ok" }).probe(configuration: anthropic)
        XCTAssertTrue(aVisFailRes.reachable)
        XCTAssertEqual(aVisFailRes.detectedAcceptsStillImages, false)

        let a401 = M4bMockTransport(streamHandler: { req in HTTPByteStreamResponse(statusCode: 401, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.finish() }) })
        let a401Res = await ConnectionCapabilityProber(transport: a401, apiKeyProvider: { _ in "sk-ant-bad" }).probe(configuration: anthropic)
        XCTAssertFalse(a401Res.reachable)
        XCTAssertTrue(a401Res.errorDescription?.contains("401/403") == true)

        let aNet = M4bMockTransport(streamHandler: { _ in throw URLError(.cannotConnectToHost) })
        let aNetRes = await ConnectionCapabilityProber(transport: aNet, apiKeyProvider: { _ in "sk-ant-ok" }).probe(configuration: anthropic)
        XCTAssertFalse(aNetRes.reachable)

        let abortSource = AbortEpochSource(); let aborted = abortSource.issueToken(isSessionActing: false); abortSource.bumpEpoch()
        let aAbortRes = await ConnectionCapabilityProber(transport: aOK, apiKeyProvider: { _ in "sk-ant-ok" }).probe(configuration: anthropic, abortToken: aborted)
        XCTAssertFalse(aAbortRes.reachable)
        XCTAssertEqual(aAbortRes.errorDescription, "Connection probe cancelled.")

        // In-flight abort during stream returns cancelled failure (R2 P2-4 / R1 P3-1)
        let midAbortSource = AbortEpochSource()
        let midAbortToken = midAbortSource.issueToken(isSessionActing: false)
        let aMidAbort = M4bMockTransport(streamHandler: { req in
            midAbortSource.bumpEpoch()
            return try Self.makeAnthropicOKStream(url: req.url)
        })
        let aMidRes = await ConnectionCapabilityProber(transport: aMidAbort, apiKeyProvider: { _ in "sk-ant-ok" }).probe(configuration: anthropic, abortToken: midAbortToken)
        XCTAssertFalse(aMidRes.reachable)
        XCTAssertEqual(aMidRes.errorDescription, "Connection probe cancelled.")

        // Huge finite Retry-After never traps on Int conversion (R2 P2-6)
        let aHugeRetry = M4bMockTransport(streamHandler: { req in
            HTTPByteStreamResponse(statusCode: 529, headers: ["Retry-After": String(Double.greatestFiniteMagnitude)], url: req.url, chunks: AsyncThrowingStream { $0.finish() })
        })
        let aHugeRes = await ConnectionCapabilityProber(transport: aHugeRetry, apiKeyProvider: { _ in "sk-ant-ok" }).probe(configuration: anthropic)
        XCTAssertFalse(aHugeRes.reachable)
        XCTAssertTrue(aHugeRes.errorDescription?.contains("Rate or plan quota limit reached") == true)

        // 2. Gemini AI Studio real HTTP 200 (text + 1x1 PNG vision) & 401
        let gOK = M4bMockTransport(streamHandler: { req in try Self.makeGeminiOKStream(url: req.url) })
        let gOKRes = await ConnectionCapabilityProber(transport: gOK, apiKeyProvider: { _ in "AIza-ok" }).probe(configuration: gemini)
        XCTAssertTrue(gOKRes.reachable)
        XCTAssertEqual(gOKRes.detectedAcceptsStillImages, true)
        XCTAssertEqual(gOK.recordedRequests.count, 2)
        XCTAssertTrue((String(data: gOK.recordedRequests[1].httpBody ?? Data(), encoding: .utf8) ?? "").contains("inlineData"))
        XCTAssertNil(gOKRes.vertexADCDisclosure)
        let g401 = M4bMockTransport(streamHandler: { req in HTTPByteStreamResponse(statusCode: 401, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.finish() }) })
        let g401Res = await ConnectionCapabilityProber(transport: g401, apiKeyProvider: { _ in "AIza-bad" }).probe(configuration: gemini)
        XCTAssertFalse(g401Res.reachable)

        // 3. Vertex AI ADC: unselected MUST NOT touch ADC or HTTP; selected reads ADC, probes Vertex SSE, and returns disclosure
        let vTransport = M4bMockTransport(
            sendHandler: { req in
                let body = Data(#"{"access_token":"ya29.test-tok","expires_in":3600,"scope":"https://www.googleapis.com/auth/cloud-platform"}"#.utf8)
                return HTTPResponseData(statusCode: 200, headers: ["Content-Type": "application/json"], body: body, url: req.url)
            },
            streamHandler: { req in try Self.makeGeminiOKStream(url: req.url) }
        )
        let adcClient = GoogleADCAuthClient(transport: vTransport, adcFileURLOverride: adcURL)
        let vProber = ConnectionCapabilityProber(transport: vTransport, googleADCClient: adcClient)
        let vBlocked = await vProber.probe(configuration: vertex, abortToken: .never, allowVertexADCCredentialRead: false)
        XCTAssertFalse(vBlocked.reachable)
        XCTAssertEqual(vTransport.recordedRequests.count, 0)

        let vAllowed = await vProber.probe(configuration: vertex, abortToken: .never, allowVertexADCCredentialRead: true)
        XCTAssertTrue(vAllowed.reachable)
        XCTAssertEqual(vAllowed.vertexADCDisclosure?.projectID, "proj-1")
        XCTAssertEqual(vAllowed.vertexADCDisclosure?.location, "us-central1")
        XCTAssertEqual(vAllowed.vertexADCDisclosure?.principalHint, "dev@example.com")
        XCTAssertEqual(vAllowed.vertexADCDisclosure?.billingProjectNotice, "GCP Billing (Quota: quota-1 / Resource: proj-1)")
        XCTAssertTrue(vAllowed.vertexADCDisclosure?.resolvedScopes.contains(GoogleADCAuthClient.cloudPlatformScope) == true)
        XCTAssertEqual(vAllowed.resolvedProvenanceBadge?.vertexADCDisclosure?.principalHint, "dev@example.com")
        XCTAssertEqual(vAllowed.resolvedProvenanceBadge?.payerLabel, "GCP Billing (Quota: quota-1 / Resource: proj-1)")

        // 4. OpenCode pre-aborted + resolved post-preflight provenance propagation (vision unprobed -> nil)
        let oAborted = await ConnectionCapabilityProber().probe(configuration: openCode, abortToken: aborted)
        XCTAssertFalse(oAborted.reachable)
        XCTAssertEqual(oAborted.errorDescription, "Connection probe cancelled.")
        let oProber = ConnectionCapabilityProber(providerBackendFactory: { StubOpenCodeProbeBackend(id: .openCode(endpointID: $0.id)) })
        let oRes = await oProber.probe(configuration: openCode)
        XCTAssertTrue(oRes.reachable)
        XCTAssertNil(oRes.detectedAcceptsStillImages)
        XCTAssertEqual(oRes.resolvedProvenanceBadge?.brainLabel, "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1")
    }

    func testHTTPSOnlyEnforcementAndStructuredJSONOverrideOffForAnthropicAndGemini() async throws {
        let httpAnthropic = EndpointConfiguration(preset: .anthropicAPI, baseURLString: "http://api.anthropic.com", modelIdentifier: "claude-sonnet-4-6")
        let httpGemini = EndpointConfiguration(preset: .geminiAPI, baseURLString: "http://generativelanguage.googleapis.com", modelIdentifier: "gemini-2.5-flash")
        let builder = LiveModelBackendBuilder()
        for bad in [httpAnthropic, httpGemini] {
            XCTAssertNotNil(ProviderConfigurationStore.validateEndpointConfiguration(bad))
            do {
                _ = try await builder.makeBackend(for: .configuredEndpoint(endpointID: bad.id), endpoints: [bad])
                XCTFail("Expected builder HTTPS rejection for \(bad.preset)")
            } catch let err as ProviderError {
                XCTAssertEqual(err, .modelUnavailable(.runtimeMissingOrInvalid))
            }
        }
        XCTAssertNil(AnthropicAPIBackend.resolveOrigin(from: httpAnthropic))
        XCTAssertNil(AnthropicAPIBackend.resolveMessagesURL(from: httpAnthropic))
        XCTAssertNil(GeminiVertexBackend.resolveOrigin(authMode: .aiStudioAPIKey, configuration: httpGemini))

        // structuredJSONOverride == false omits tool_choice/tools (Anthropic) and responseSchema/responseMimeType (Gemini)
        var aNoJSON = EndpointConfiguration(preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", modelIdentifier: "claude-sonnet-4-6")
        aNoJSON.structuredJSONOverride = false
        let aTextTransport = M4bMockTransport(streamHandler: { req in
            let json = #"{"mode":"done","replyText":"plain","annotations":null,"action":null}"#
            let esc = try String(data: JSONSerialization.data(withJSONObject: json, options: .fragmentsAllowed), encoding: .utf8)!
            let frames = [
                "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5}}}\n\n",
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
                "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\(esc)}}\n\n",
                "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
                "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n",
                "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
            ]
            return HTTPByteStreamResponse(statusCode: 200, headers: [:], url: req.url, chunks: AsyncThrowingStream { c in
                for f in frames { c.yield(Data(f.utf8)) }; c.finish()
            })
        })
        let aBackend = AnthropicAPIBackend(configuration: aNoJSON, transport: aTextTransport, apiKeyProvider: { "sk-ant-ok" })
        let aCaps = await aBackend.capabilities()
        XCTAssertEqual(aCaps.structuredOutput, .promptValidatedJSON)
        var aGotDone = false
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "u"))
        for try await ev in aBackend.decide(request: req, abortToken: .never) {
            if case .completed(let d, _) = ev { aGotDone = (d.replyText == "plain") }
        }
        XCTAssertTrue(aGotDone)
        let aBody = try JSONSerialization.jsonObject(with: XCTUnwrap(aTextTransport.recordedRequests[0].httpBody)) as? [String: Any]
        XCTAssertNil(aBody?["tools"])
        XCTAssertNil(aBody?["tool_choice"])

        var gNoJSON = EndpointConfiguration(preset: .geminiAPI, baseURLString: "https://generativelanguage.googleapis.com", modelIdentifier: "gemini-2.5-flash")
        gNoJSON.structuredJSONOverride = false
        let gTextTransport = M4bMockTransport(streamHandler: { req in try Self.makeGeminiOKStream(url: req.url) })
        let gBackend = GeminiVertexBackend(configuration: gNoJSON, authMode: .aiStudioAPIKey, transport: gTextTransport, apiKeyProvider: { "AIza-ok" })
        let gCaps = await gBackend.capabilities()
        XCTAssertEqual(gCaps.structuredOutput, .promptValidatedJSON)
        for try await _ in gBackend.decide(request: req, abortToken: .never) {}
        let gBody = try JSONSerialization.jsonObject(with: XCTUnwrap(gTextTransport.recordedRequests[0].httpBody)) as? [String: Any]
        let gGen = gBody?["generationConfig"] as? [String: Any]
        XCTAssertNil(gGen?["responseMimeType"])
        XCTAssertNil(gGen?["responseSchema"])
    }

    func testVertexReadinessAndADCAbortAndRegularExecutionHugeRetryAfterClamping() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let adcURL = dir.appendingPathComponent("adc.json")
        let adcJSON: [String: Any] = [
            "type": "authorized_user", "client_id": "cid-1", "client_secret": "csec-1",
            "refresh_token": "rt-1", "quota_project_id": "quota-1", "account": "dev@example.com"
        ]
        try JSONSerialization.data(withJSONObject: adcJSON).write(to: adcURL)
        _ = Darwin.chmod(adcURL.path, 0o600)

        // R3 #2: pre-aborted readiness never reads ADC (even if file removed)
        let abortSrc = AbortEpochSource()
        let preAborted = abortSrc.issueToken(isSessionActing: false)
        abortSrc.bumpEpoch()
        let missingADC = GoogleADCAuthClient(adcFileURLOverride: dir.appendingPathComponent("missing.json"))
        let vertex = EndpointConfiguration(preset: .geminiVertexADC, baseURLString: "", modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let vBackend = GeminiVertexBackend(configuration: vertex, authMode: .vertexAIADC(projectID: "proj-1", location: "us-central1"), adcClient: missingADC)
        let preReadiness = await vBackend.probeReadiness(abortToken: preAborted)
        XCTAssertEqual(preReadiness, .networkError("Readiness probe cancelled."))

        // R3 #2 / R5 P3-2a: mid-OAuth-exchange abort after token parse cancels before post-exchange ADC reload
        let adcMidURL = dir.appendingPathComponent("adc-mid.json")
        try JSONSerialization.data(withJSONObject: adcJSON).write(to: adcMidURL)
        _ = Darwin.chmod(adcMidURL.path, 0o600)
        let midSrc = AbortEpochSource()
        let midTok = midSrc.issueToken(isSessionActing: false)
        let midTransport = M4bMockTransport(sendHandler: { req in
            let body = Data(#"{"access_token":"ya29.mid","expires_in":3600,"scope":"https://www.googleapis.com/auth/cloud-platform"}"#.utf8)
            return HTTPResponseData(statusCode: 200, headers: ["Content-Type": "application/json"], body: body, url: req.url)
        })
        let midADC = GoogleADCAuthClient(transport: midTransport, adcFileURLOverride: adcMidURL)
        await midADC.setOnAfterTokenParseBeforePostExchangeReloadForTesting {
            midSrc.bumpEpoch()
            try? FileManager.default.removeItem(at: adcMidURL)
        }
        do {
            _ = try await midADC.resolveAccessToken(abortToken: midTok)
            XCTFail("Expected cancellation before post-exchange ADC reload")
        } catch let err as ProviderError {
            XCTAssertEqual(err, .cancelled)
        }

        // R3 #4 / R5 P3-2b: Regular Anthropic 529, Gemini 429/503, and OriginPinnedHTTPClient 429 return raw clamped Retry-After
        let a529 = M4bMockTransport(streamHandler: { req in
            HTTPByteStreamResponse(statusCode: 529, headers: ["Retry-After": String(Double.greatestFiniteMagnitude)], url: req.url, chunks: AsyncThrowingStream { $0.finish() })
        })
        let aCfg = EndpointConfiguration(preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", modelIdentifier: "claude-sonnet-4-6")
        let aBackend = AnthropicAPIBackend(configuration: aCfg, transport: a529, apiKeyProvider: { "sk-ant-ok" })
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "u"))
        do {
            for try await _ in aBackend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected quotaOrRateLimited on 529")
        } catch ProviderError.quotaOrRateLimited(let retry) {
            XCTAssertEqual(retry, Double(Int32.max))
        }

        let g429 = M4bMockTransport(streamHandler: { req in
            HTTPByteStreamResponse(statusCode: 429, headers: ["Retry-After": "1e308"], url: req.url, chunks: AsyncThrowingStream { $0.finish() })
        })
        let gCfg = EndpointConfiguration(preset: .geminiAPI, baseURLString: "https://generativelanguage.googleapis.com", modelIdentifier: "gemini-2.5-flash")
        let gBackend = GeminiVertexBackend(configuration: gCfg, authMode: .aiStudioAPIKey, transport: g429, apiKeyProvider: { "AIza-ok" })
        do {
            for try await _ in gBackend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected quotaOrRateLimited on Gemini 429")
        } catch ProviderError.quotaOrRateLimited(let retry) {
            XCTAssertEqual(retry, Double(Int32.max))
        }

        let g503 = M4bMockTransport(streamHandler: { req in
            let body = Data(#"{"error":{"code":503,"status":"RESOURCE_EXHAUSTED","message":"quota"}}"#.utf8)
            return HTTPByteStreamResponse(statusCode: 503, headers: ["Retry-After": "1e308"], url: req.url, chunks: AsyncThrowingStream { $0.yield(body); $0.finish() })
        })
        let gBackend503 = GeminiVertexBackend(configuration: gCfg, authMode: .aiStudioAPIKey, transport: g503, apiKeyProvider: { "AIza-ok" })
        do {
            for try await _ in gBackend503.decide(request: req, abortToken: .never) {}
            XCTFail("Expected quotaOrRateLimited on Gemini 503")
        } catch ProviderError.quotaOrRateLimited(let retry) {
            XCTAssertEqual(retry, Double(Int32.max))
        }

        let http429 = M4bMockTransport(sendHandler: { req in
            HTTPResponseData(statusCode: 429, headers: ["Retry-After": "1e308"], body: Data(), url: req.url)
        })
        let pinned = OriginPinnedHTTPClient(pinnedOrigin: CanonicalOrigin(scheme: "https", host: "api.example.com", port: 443), transport: http429, sleep: { _ in })
        var r = URLRequest(url: URL(string: "https://api.example.com/v1/test")!); r.httpMethod = "POST"
        do {
            _ = try await pinned.send(r, bearerToken: nil, abortToken: .never)
            XCTFail("Expected quotaOrRateLimited on 429")
        } catch ProviderError.quotaOrRateLimited(let retry) {
            XCTAssertEqual(retry, Double(Int32.max))
        }
    }

    func testConnectionCapabilityProberDistinguishesIndeterminateVisionErrorsFromExplicitRejection() async throws {
        let cfg = EndpointConfiguration(displayName: "Claude", preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", apiStyle: .chatCompletions, modelIdentifier: "claude-sonnet-4-6")

        let makeProber: (@escaping @Sendable (Int, URLRequest) async throws -> HTTPByteStreamResponse) -> ConnectionCapabilityProber = { handler in
            let counter = OSAllocatedUnfairLock<Int>(initialState: 0)
            let transport = M4bMockTransport(streamHandler: { req in
                let idx = counter.withLock { c in let v = c; c += 1; return v }
                return try await handler(idx, req)
            })
            return ConnectionCapabilityProber(transport: transport, apiKeyProvider: { _ in "sk-ant-ok" }, sleep: { _ in })
        }

        // Timeout on 2nd (1x1 PNG) turn -> reachable: true, detectedAcceptsStillImages: nil (indeterminate)
        let timeoutResult = await makeProber { idx, req in
            if idx == 0 { return try Self.makeAnthropicOKStream(url: req.url) }
            throw URLError(.timedOut)
        }.probe(configuration: cfg, abortToken: .never)
        XCTAssertTrue(timeoutResult.reachable)
        XCTAssertNil(timeoutResult.detectedAcceptsStillImages)

        // HTTP 500 on 2nd turn -> reachable: true, detectedAcceptsStillImages: nil
        let server500Result = await makeProber { idx, req in
            if idx == 0 { return try Self.makeAnthropicOKStream(url: req.url) }
            return HTTPByteStreamResponse(statusCode: 500, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.yield(Data("internal error".utf8)); $0.finish() })
        }.probe(configuration: cfg, abortToken: .never)
        XCTAssertTrue(server500Result.reachable)
        XCTAssertNil(server500Result.detectedAcceptsStillImages)

        // Malformed JSON / invalidStructuredOutput on 2nd turn -> reachable: true, detectedAcceptsStillImages: nil
        let badJSONResult = await makeProber { idx, req in
            if idx == 0 { return try Self.makeAnthropicOKStream(url: req.url) }
            return HTTPByteStreamResponse(statusCode: 200, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.yield(Data("data: {bad\n\n".utf8)); $0.finish() })
        }.probe(configuration: cfg, abortToken: .never)
        XCTAssertTrue(badJSONResult.reachable)
        XCTAssertNil(badJSONResult.detectedAcceptsStillImages)

        // Explicit HTTP 400 on 2nd turn -> reachable: true, detectedAcceptsStillImages: false
        let reject400Result = await makeProber { idx, req in
            if idx == 0 { return try Self.makeAnthropicOKStream(url: req.url) }
            return HTTPByteStreamResponse(statusCode: 400, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.yield(Data(#"{"error":{"message":"images not supported"}}"#.utf8)); $0.finish() })
        }.probe(configuration: cfg, abortToken: .never)
        XCTAssertTrue(reject400Result.reachable)
        XCTAssertEqual(reject400Result.detectedAcceptsStillImages, false)

        // R5 P3: Gemini 400 "Invalid argument" -> false, Gemini 503 "Unable to process image" -> nil
        let gCfg = EndpointConfiguration(displayName: "Gemini", preset: .geminiAPI, baseURLString: "https://generativelanguage.googleapis.com", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash")
        let makeGeminiProber: (@escaping @Sendable (Int, URLRequest) async throws -> HTTPByteStreamResponse) -> ConnectionCapabilityProber = { handler in
            let counter = OSAllocatedUnfairLock<Int>(initialState: 0)
            let transport = M4bMockTransport(streamHandler: { req in
                let idx = counter.withLock { c in let v = c; c += 1; return v }
                return try await handler(idx, req)
            })
            return ConnectionCapabilityProber(transport: transport, apiKeyProvider: { _ in "AIza-ok" }, sleep: { _ in })
        }
        let gReject400 = await makeGeminiProber { idx, req in
            if idx == 0 { return try Self.makeGeminiOKStream(url: req.url) }
            let body = Data(#"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"Invalid argument"}}"#.utf8)
            return HTTPByteStreamResponse(statusCode: 400, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.yield(body); $0.finish() })
        }.probe(configuration: gCfg, abortToken: .never)
        XCTAssertTrue(gReject400.reachable)
        XCTAssertEqual(gReject400.detectedAcceptsStillImages, false)

        let gServer503 = await makeGeminiProber { idx, req in
            if idx == 0 { return try Self.makeGeminiOKStream(url: req.url) }
            let body = Data(#"{"error":{"code":503,"status":"UNAVAILABLE","message":"Unable to process image"}}"#.utf8)
            return HTTPByteStreamResponse(statusCode: 503, headers: [:], url: req.url, chunks: AsyncThrowingStream { $0.yield(body); $0.finish() })
        }.probe(configuration: gCfg, abortToken: .never)
        XCTAssertTrue(gServer503.reachable)
        XCTAssertNil(gServer503.detectedAcceptsStillImages)
    }

    func testPromptRendererMasksAXSecureTextFieldValues() {
        let secureRole = CandidateElement(id: "#e1", snapshotEpoch: 1, pid: 10, bundleID: "com.apple.Terminal", windowID: 1, role: "AXSecureTextField", title: "Password", valuePreview: "super-secret-value", screenRectPt: .init(x: 0, y: 0, width: 100, height: 24))
        let secureSubrole = CandidateElement(id: "#e2", snapshotEpoch: 1, pid: 10, bundleID: "com.apple.Safari", windowID: 2, role: "AXTextField", subrole: "AXSecureTextField", title: "Token", valuePreview: "sk-ant-999", screenRectPt: .init(x: 0, y: 30, width: 100, height: 24))
        let normal = CandidateElement(id: "#e3", snapshotEpoch: 1, pid: 10, bundleID: "com.apple.TextEdit", windowID: 3, role: "AXTextField", title: "Title", valuePreview: "Hello", screenRectPt: .init(x: 0, y: 60, width: 100, height: 24))
        XCTAssertTrue(PromptRenderer.renderCandidateRow(secureRole).contains("value=\"[secure field]\""))
        XCTAssertFalse(PromptRenderer.renderCandidateRow(secureRole).contains("super-secret-value"))
        XCTAssertTrue(PromptRenderer.renderCandidateRow(secureSubrole).contains("value=\"[secure field]\""))
        XCTAssertFalse(PromptRenderer.renderCandidateRow(secureSubrole).contains("sk-ant-999"))
        XCTAssertTrue(PromptRenderer.renderCandidateRow(normal).contains("value=\"Hello\""))
    }

    func testR7VertexADCTokenAndDisclosureStayPinnedAndNonVertexProbeUnregistersCallbacks() async throws {
        // R6 P2-2: Swapping ADC file after resolveAccessToken must NOT change billing/principal disclosure for the in-flight request
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let adcURL = dir.appendingPathComponent("adc-swap.json")
        let adcOld: [String: Any] = [
            "type": "authorized_user", "client_id": "cid-old", "client_secret": "csec-old",
            "refresh_token": "rt-old", "quota_project_id": "quota-old", "account": "old@example.com"
        ]
        let adcNew: [String: Any] = [
            "type": "authorized_user", "client_id": "cid-new", "client_secret": "csec-new",
            "refresh_token": "rt-new", "quota_project_id": "quota-new", "account": "new@example.com"
        ]
        try JSONSerialization.data(withJSONObject: adcOld).write(to: adcURL)
        _ = Darwin.chmod(adcURL.path, 0o600)

        let adcTransport = M4bMockTransport(sendHandler: { req in
            let body = Data(#"{"access_token":"ya29.old","expires_in":3600,"scope":"https://www.googleapis.com/auth/cloud-platform"}"#.utf8)
            return HTTPResponseData(statusCode: 200, headers: ["Content-Type": "application/json"], body: body, url: req.url)
        })
        let adcNewData = try JSONSerialization.data(withJSONObject: adcNew)
        let adcClient = GoogleADCAuthClient(transport: adcTransport, adcFileURLOverride: adcURL)
        await adcClient.setOnAfterTokenResolvedForTesting {
            try? adcNewData.write(to: adcURL)
            _ = Darwin.chmod(adcURL.path, 0o600)
        }
        let vertexCfg = EndpointConfiguration(preset: .geminiVertexADC, baseURLString: "", modelIdentifier: "gemini-2.5-flash", vertexProjectID: "proj-1", vertexLocation: "us-central1")
        let vertexTransport = M4bMockTransport(streamHandler: { req in try Self.makeGeminiOKStream(url: req.url) })
        let vBackend = GeminiVertexBackend(configuration: vertexCfg, authMode: .vertexAIADC(projectID: "proj-1", location: "us-central1"), transport: vertexTransport, adcClient: adcClient)
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "u"))
        for try await _ in vBackend.decide(request: req, abortToken: .never) {}
        XCTAssertEqual(vertexTransport.recordedRequests.first?.value(forHTTPHeaderField: "x-goog-user-project"), "quota-old")
        let badge = await vBackend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(badge.vertexADCDisclosure?.principalHint, "old@example.com")
        XCTAssertTrue(badge.vertexADCDisclosure?.billingProjectNotice.contains("quota-old") == true)
        XCTAssertFalse(badge.vertexADCDisclosure?.billingProjectNotice.contains("quota-new") == true)

        // R6 P2-3 / R7 P3: 10 back-to-back non-Vertex ConnectionCapabilityProber runs must synchronously leave zero abort callbacks registered (no sleep)
        let aSource = AbortEpochSource()
        let aToken = aSource.issueToken(isSessionActing: false)
        let aTransport = M4bMockTransport(streamHandler: { req in try Self.makeAnthropicOKStream(url: req.url) })
        let aCfg = EndpointConfiguration(displayName: "Claude", preset: .anthropicAPI, baseURLString: "https://api.anthropic.com", apiStyle: .chatCompletions, modelIdentifier: "claude-sonnet-4-6")
        let aProber = ConnectionCapabilityProber(transport: aTransport, apiKeyProvider: { _ in "sk-ant-ok" }, sleep: { _ in })
        for _ in 0..<10 {
            let aProbe = await aProber.probe(configuration: aCfg, abortToken: aToken)
            XCTAssertTrue(aProbe.reachable)
            XCTAssertEqual(aSource.registeredCallbackCountForTesting, 0)
        }

        let gSource = AbortEpochSource()
        let gToken = gSource.issueToken(isSessionActing: false)
        let gTransport = M4bMockTransport(streamHandler: { req in try Self.makeGeminiOKStream(url: req.url) })
        let gCfg = EndpointConfiguration(displayName: "Gemini", preset: .geminiAPI, baseURLString: "https://generativelanguage.googleapis.com", apiStyle: .chatCompletions, modelIdentifier: "gemini-2.5-flash")
        let gProber = ConnectionCapabilityProber(transport: gTransport, apiKeyProvider: { _ in "AIza-ok" }, sleep: { _ in })
        for _ in 0..<10 {
            let gProbe = await gProber.probe(configuration: gCfg, abortToken: gToken)
            XCTAssertTrue(gProbe.reachable)
            XCTAssertEqual(gSource.registeredCallbackCountForTesting, 0)
        }

        // R7 P2: Concurrent readiness probe after ADC swap must NOT overwrite active or turn-pinned Vertex disclosure
        let r8Dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: r8Dir) }
        let r8ADCURL = r8Dir.appendingPathComponent("adc-concurrent.json")
        try JSONSerialization.data(withJSONObject: adcOld).write(to: r8ADCURL)
        _ = Darwin.chmod(r8ADCURL.path, 0o600)
        let r8ADCTx = M4bMockTransport(sendHandler: { req in
            let body = Data(#"{"access_token":"ya29.turn1","expires_in":3600,"scope":"https://www.googleapis.com/auth/cloud-platform"}"#.utf8)
            return HTTPResponseData(statusCode: 200, headers: ["Content-Type": "application/json"], body: body, url: req.url)
        })
        let r8ADCClient = GoogleADCAuthClient(transport: r8ADCTx, adcFileURLOverride: r8ADCURL)
        let streamGate = M4bAsyncGate()
        let r8VertexTx = M4bMockTransport(streamHandler: { req in
            await streamGate.enterAndWait()
            return try Self.makeGeminiOKStream(url: req.url)
        })
        let r8Backend = GeminiVertexBackend(configuration: vertexCfg, authMode: .vertexAIADC(projectID: "proj-1", location: "us-central1"), transport: r8VertexTx, adcClient: r8ADCClient)
        let turnID = UUID()
        let turnReq = DecisionRequest(turnID: turnID, snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "u"))
        let turnTask = Task {
            for try await _ in r8Backend.decide(request: turnReq, abortToken: .never) {}
        }
        await streamGate.waitUntilEntered()
        // Swap ADC to new account and run concurrent readiness probe while turn is mid-stream
        try adcNewData.write(to: r8ADCURL)
        _ = Darwin.chmod(r8ADCURL.path, 0o600)
        let midReadiness = await r8Backend.probeReadiness()
        XCTAssertEqual(midReadiness, .ready)
        let midBadge = await r8Backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(midBadge.vertexADCDisclosure?.principalHint, "old@example.com")
        XCTAssertTrue(midBadge.vertexADCDisclosure?.billingProjectNotice.contains("quota-old") == true)
        await streamGate.release()
        try await turnTask.value
        let postTurnScoped = await r8Backend.provenance(forTurnID: turnID, activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(postTurnScoped.vertexADCDisclosure?.principalHint, "old@example.com")
        let postTurnLatest = await r8Backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(postTurnLatest.vertexADCDisclosure?.principalHint, "old@example.com")
        // Idle readiness refresh updates default provenance to new ADC while turn-scoped lookup preserves turn 1
        let idleReadiness = await r8Backend.probeReadiness()
        XCTAssertEqual(idleReadiness, .ready)
        let idleBadge = await r8Backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(idleBadge.vertexADCDisclosure?.principalHint, "new@example.com")
        XCTAssertTrue(idleBadge.vertexADCDisclosure?.billingProjectNotice.contains("quota-new") == true)
        let preservedTurnScoped = await r8Backend.provenance(forTurnID: turnID, activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(preservedTurnScoped.vertexADCDisclosure?.principalHint, "old@example.com")
    }
}

private actor M4bAsyncGate {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func enterAndWait() async {
        entered = true
        let w = enteredWaiters; enteredWaiters.removeAll(); w.forEach { $0.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }
    func release() {
        let w = releaseWaiters; releaseWaiters.removeAll(); w.forEach { $0.resume() }
    }
}
