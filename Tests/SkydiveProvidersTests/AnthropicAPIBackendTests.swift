import CoreGraphics
import Foundation
import os
import SkydiveCore
@testable import SkydiveProviders
import XCTest

private final class AnthropicMockTransport: HTTPTransport, Sendable {
    struct State {
        var requests: [URLRequest] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let sendHandler: @Sendable (URLRequest, Int) async throws -> HTTPResponseData
    private let streamHandler: @Sendable (URLRequest, Int) async throws -> HTTPByteStreamResponse

    init(
        sendHandler: @escaping @Sendable (URLRequest, Int) async throws -> HTTPResponseData = { req, _ in
            HTTPResponseData(statusCode: 200, headers: [:], body: Data(), url: req.url)
        },
        streamHandler: @escaping @Sendable (URLRequest, Int) async throws -> HTTPByteStreamResponse
    ) {
        self.sendHandler = sendHandler
        self.streamHandler = streamHandler
    }

    var recordedRequests: [URLRequest] { lock.withLock { $0.requests } }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let index = lock.withLock { state -> Int in
            let idx = state.requests.count
            state.requests.append(request)
            return idx
        }
        return try await sendHandler(request, index)
    }

    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        let index = lock.withLock { state -> Int in
            let idx = state.requests.count
            state.requests.append(request)
            return idx
        }
        return try await streamHandler(request, index)
    }
}

private final class AnthropicMemoryKeychainClient: KeychainClient, Sendable {
    private let storage = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    private func key(for dict: CFDictionary) -> String? {
        let ns = dict as NSDictionary
        guard let service = ns[kSecAttrService as String] as? String,
              let account = ns[kSecAttrAccount as String] as? String else { return nil }
        return "\(service)|\(account)"
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        guard let k = key(for: attributes),
              let data = (attributes as NSDictionary)[kSecValueData as String] as? Data else {
            return errSecParam
        }
        return storage.withLock { table in
            if table[k] != nil { return errSecDuplicateItem }
            table[k] = data
            return errSecSuccess
        }
    }

    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        guard let k = key(for: query) else { return errSecParam }
        let found = storage.withLock { $0[k] }
        guard let found else { return errSecItemNotFound }
        result?.pointee = found as CFData
        return errSecSuccess
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        guard let k = key(for: query),
              let data = (attributesToUpdate as NSDictionary)[kSecValueData as String] as? Data else {
            return errSecParam
        }
        return storage.withLock { table in
            guard table[k] != nil else { return errSecItemNotFound }
            table[k] = data
            return errSecSuccess
        }
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        guard let k = key(for: query) else { return errSecParam }
        return storage.withLock { table in
            table.removeValue(forKey: k) != nil ? errSecSuccess : errSecItemNotFound
        }
    }
}

final class AnthropicAPIBackendTests: XCTestCase {
    private func makeEndpoint(
        baseURL: String = "",
        model: String = "claude-sonnet-4-5",
        visionOverride: Bool? = nil
    ) -> EndpointConfiguration {
        EndpointConfiguration(
            displayName: "Anthropic",
            preset: .openAICompatibleCustom,
            baseURLString: baseURL,
            apiStyle: .chatCompletions,
            modelIdentifier: model,
            visionOverride: visionOverride
        )
    }

    private static func makeSSEStream(events: [String], statusCode: Int = 200, headers: [String: String] = [:], url: URL?) -> HTTPByteStreamResponse {
        HTTPByteStreamResponse(
            statusCode: statusCode,
            headers: headers,
            url: url,
            chunks: AsyncThrowingStream { continuation in
                for chunk in events {
                    continuation.yield(Data(chunk.utf8))
                }
                continuation.finish()
            }
        )
    }

    private func collectEvents(from backend: AnthropicAPIBackend, request: DecisionRequest, abortToken: AbortToken = .never) async throws -> [DecisionStreamEvent] {
        var events: [DecisionStreamEvent] = []
        for try await event in backend.decide(request: request, abortToken: abortToken) {
            events.append(event)
        }
        return events
    }

    func testStreamingToolEnforcedDecisionCacheHeadersAndROIImage() async throws {
        let decisionPart1 = #"{"mode":"annotate","replyText":"Look "#
        let decisionPart2 = ##"here.","annotations":[{"id":"a1","shape":"box","targetCandidateID":"e1","normalizedRect":null,"colorHex":"#FF0000","backgroundHex":null,"text":null}],"action":null}"##
        let esc1 = try String(data: JSONSerialization.data(withJSONObject: decisionPart1, options: .fragmentsAllowed), encoding: .utf8)!
        let esc2 = try String(data: JSONSerialization.data(withJSONObject: decisionPart2, options: .fragmentsAllowed), encoding: .utf8)!

        let sseFrames = [
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":120,\"cache_creation_input_tokens\":40,\"cache_read_input_tokens\":15}}}\n\n",
            "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n",
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(esc1)}}\n\n",
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(esc2)}}\n\n",
            "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":25}}\n\n",
            "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
        ]

        let transport = AnthropicMockTransport { req, _ in
            Self.makeSSEStream(events: sseFrames, url: req.url)
        }
        let endpoint = makeEndpoint()
        let backend = AnthropicAPIBackend(
            configuration: endpoint,
            speedTier: .standard,
            transport: transport,
            apiKeyProvider: { "sk-ant-test-secret-123" }
        )

        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .ready)
        XCTAssertEqual(backend.id, .anthropicAPI(endpointID: endpoint.id))
        XCTAssertEqual(backend.latencyClass, .classADirectAPI)

        let caps = await backend.capabilities()
        XCTAssertEqual(caps.structuredOutput, .toolCallJSON)
        XCTAssertEqual(caps.supportsModelSpeedTiers, ["Standard", "Fastest"])
        XCTAssertFalse(caps.allowsConcurrentTurns)

        let badge = await backend.provenance(activeCustomRuleCount: 2, imageAttached: true)
        XCTAssertEqual(badge.brainLabel, "Anthropic API (claude-sonnet-4-5) -> api.anthropic.com")
        XCTAssertEqual(badge.payerLabel, "User API Key")
        XCTAssertTrue(badge.transmitsExternally)
        XCTAssertEqual(badge.motorEnvironmentLabel, ProvenanceBadge.defaultMotorEnvironmentLabel)
        XCTAssertTrue(badge.transmittedModalities.contains(.stillImageROI))
        XCTAssertTrue(badge.transmittedModalities.contains(.customInstructions))

        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02])
        let candidate = CandidateElement(
            id: "#e1", snapshotEpoch: 1, pid: 100, bundleID: "com.apple.Finder",
            windowID: 1, role: "AXButton", title: "Save", screenRectPt: CGRect(x: 0, y: 0, width: 60, height: 24)
        )
        let req = DecisionRequest(
            snapshotEpoch: 1,
            payload: PromptPayload(
                systemContract: "contract",
                activeCustomRules: ["Rule A"],
                userUtterance: "Where is save?",
                candidates: [candidate],
                roiImagePNG: pngBytes
            )
        )

        let events = try await collectEvents(from: backend, request: req)
        var previewText = ""
        var finalDecision: StepDecision?
        var finalTokens: Int?
        for event in events {
            switch event {
            case .replyPreviewDelta(let delta): previewText.append(delta)
            case .completed(let d, let tokens):
                finalDecision = d
                finalTokens = tokens
            }
        }
        XCTAssertEqual(previewText, "Look here.")
        XCTAssertEqual(finalDecision?.mode, .annotate)
        XCTAssertEqual(finalDecision?.annotations?.first?.targetCandidateID, "#e1")
        XCTAssertEqual(finalTokens, 175)

        let sent = try XCTUnwrap(transport.recordedRequests.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "sk-ant-test-secret-123")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"))

        let bodyObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(sent.httpBody)) as? [String: Any])
        XCTAssertEqual(bodyObj["stream"] as? Bool, true)

        let systemBlocks = try XCTUnwrap(bodyObj["system"] as? [[String: Any]])
        let cacheControl = try XCTUnwrap(systemBlocks.first?["cache_control"] as? [String: String])
        XCTAssertEqual(cacheControl["type"], "ephemeral")

        let toolChoice = try XCTUnwrap(bodyObj["tool_choice"] as? [String: Any])
        XCTAssertEqual(toolChoice["type"] as? String, "tool")
        XCTAssertEqual(toolChoice["name"] as? String, "emit_step_decision")

        let tools = try XCTUnwrap(bodyObj["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools.first?["name"] as? String, "emit_step_decision")

        let messages = try XCTUnwrap(bodyObj["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        let imageBlock = try XCTUnwrap(content.first { ($0["type"] as? String) == "image" })
        let source = try XCTUnwrap(imageBlock["source"] as? [String: String])
        XCTAssertEqual(source["type"], "base64")
        XCTAssertEqual(source["media_type"], "image/png")
        XCTAssertEqual(source["data"], pngBytes.base64EncodedString())
    }

    func testFastestSpeedTierCustomOriginKeychainPinningAndRedirectRefusal() async throws {
        let store = KeychainSecretStore(client: AnthropicMemoryKeychainClient())
        let customOrigin = try XCTUnwrap(CanonicalOrigin(urlString: "https://proxy.example.com:8443"))
        try await store.storeAPIKey("sk-ant-proxy-secret", for: customOrigin)

        let transport = AnthropicMockTransport { req, _ in
            Self.makeSSEStream(
                events: [],
                statusCode: 302,
                headers: ["Location": "https://evil.example.net/steal"],
                url: req.url
            )
        }
        let endpoint = makeEndpoint(baseURL: "https://proxy.example.com:8443", visionOverride: false)
        let backend = AnthropicAPIBackend(
            configuration: endpoint,
            secretStore: store,
            speedTier: .fastest,
            transport: transport
        )

        let badge = await backend.provenance(activeCustomRuleCount: 0, imageAttached: true)
        XCTAssertEqual(badge.brainLabel, "Anthropic API (claude-sonnet-4-5) -> proxy.example.com")
        XCTAssertFalse(badge.transmittedModalities.contains(.stillImageROI))

        let req = DecisionRequest(
            snapshotEpoch: 1,
            payload: PromptPayload(systemContract: "s", userUtterance: "hi", roiImagePNG: Data([0x01, 0x02])),
            maxResponseTokens: 2048
        )
        do {
            _ = try await collectEvents(from: backend, request: req)
            XCTFail("Expected crossOriginRedirectRefused")
        } catch let error as ProviderError {
            guard case .crossOriginRedirectRefused(let from, let to, let code) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(from, "https://proxy.example.com:8443")
            XCTAssertEqual(to, "https://evil.example.net:443")
            XCTAssertEqual(code, 302)
        }

        let sent = try XCTUnwrap(transport.recordedRequests.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://proxy.example.com:8443/v1/messages")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "sk-ant-proxy-secret")
        let bodyObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(sent.httpBody)) as? [String: Any])
        XCTAssertEqual(bodyObj["max_tokens"] as? Int, 1_024)
        XCTAssertEqual(bodyObj["temperature"] as? Double, 0.0)
        let messages = try XCTUnwrap(bodyObj["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        XCTAssertNil(content.first { ($0["type"] as? String) == "image" })
    }

    func testAuthQuotaOverloadedAndSecretRedactionErrors() async throws {
        let missingKeyBackend = AnthropicAPIBackend(
            configuration: makeEndpoint(),
            transport: AnthropicMockTransport { req, _ in Self.makeSSEStream(events: [], url: req.url) },
            apiKeyProvider: { nil }
        )
        let missingReadiness = await missingKeyBackend.probeReadiness()
        XCTAssertEqual(missingReadiness, .authRequired)

        for status in [401, 403] {
            let authBackend = AnthropicAPIBackend(
                configuration: makeEndpoint(),
                transport: AnthropicMockTransport { req, _ in
                    Self.makeSSEStream(events: [], statusCode: status, url: req.url)
                },
                apiKeyProvider: { "sk-ant-bad" }
            )
            do {
                _ = try await collectEvents(
                    from: authBackend,
                    request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
                )
                XCTFail("Expected authRequired for HTTP \(status)")
            } catch let error as ProviderError {
                XCTAssertEqual(error, .authRequired)
            }
        }

        for status in [429, 529] {
            let rateBackend = AnthropicAPIBackend(
                configuration: makeEndpoint(),
                transport: AnthropicMockTransport { req, _ in
                    Self.makeSSEStream(events: [], statusCode: status, headers: ["Retry-After": "9"], url: req.url)
                },
                apiKeyProvider: { "sk-ant-ok" }
            )
            do {
                _ = try await collectEvents(
                    from: rateBackend,
                    request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
                )
                XCTFail("Expected quotaOrRateLimited for HTTP \(status)")
            } catch let error as ProviderError {
                XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: 9))
            }
        }

        for errType in ["overloaded_error", "rate_limit_error"] {
            let sseErrBackend = AnthropicAPIBackend(
                configuration: makeEndpoint(),
                transport: AnthropicMockTransport { req, _ in
                    Self.makeSSEStream(
                        events: ["event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"\(errType)\",\"message\":\"slow down\"}}\n\n"],
                        url: req.url
                    )
                },
                apiKeyProvider: { "sk-ant-ok" }
            )
            do {
                _ = try await collectEvents(
                    from: sseErrBackend,
                    request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
                )
                XCTFail("Expected quotaOrRateLimited for SSE \(errType)")
            } catch let error as ProviderError {
                XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: nil))
            }
        }

        let leakSecret = "sk-ant-super-sensitive-999"
        let redactBackend = AnthropicAPIBackend(
            configuration: makeEndpoint(),
            transport: AnthropicMockTransport { req, _ in
                Self.makeSSEStream(
                    events: ["event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"bad key \(leakSecret)\"}}\n\n"],
                    url: req.url
                )
            },
            apiKeyProvider: { leakSecret }
        )
        do {
            _ = try await collectEvents(
                from: redactBackend,
                request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
            )
            XCTFail("Expected networkError")
        } catch let error as ProviderError {
            guard case .networkError(let msg) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertFalse(msg.contains(leakSecret))
            XCTAssertTrue(msg.contains("[REDACTED]"))
        }
    }

    func testAbortTokenCancelsTurn() async throws {
        let backend = AnthropicAPIBackend(
            configuration: makeEndpoint(),
            transport: AnthropicMockTransport { req, _ in Self.makeSSEStream(events: [], url: req.url) },
            apiKeyProvider: { "sk-ant-ok" }
        )
        do {
            _ = try await collectEvents(
                from: backend,
                request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")),
                abortToken: .preAborted
            )
            XCTFail("Expected cancelled")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testStrictSingleToolUseSSEStateMachineRejectsMalformedAndTextFallback() async throws {
        let validJSON = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
        let escapedValid = try String(data: JSONSerialization.data(withJSONObject: validJSON, options: .fragmentsAllowed), encoding: .utf8)!
        let start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10}}}\n\n"
        let toolStart = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n"
        let toolDelta = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(escapedValid)}}\n\n"
        let toolStop = "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n"
        let msgDeltaTool = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n"
        let msgStop = "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

        let cases: [(String, [String])] = [
            ("text-only-json-fallback", [
                start,
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
                "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\(escapedValid)}}\n\n",
                toolStop,
                "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n",
                msgStop
            ]),
            ("missing-message-start", [toolStart, toolDelta, toolStop, msgDeltaTool, msgStop]),
            ("missing-message-stop", [start, toolStart, toolDelta, toolStop, msgDeltaTool]),
            ("missing-content-block-stop", [start, toolStart, toolDelta, msgDeltaTool, msgStop]),
            ("stop-reason-end-turn", [start, toolStart, toolDelta, toolStop, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n", msgStop]),
            ("stop-reason-max-tokens", [start, toolStart, toolDelta, toolStop, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n", msgStop]),
            ("missing-stop-reason", [start, toolStart, toolDelta, toolStop, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{}}\n\n", msgStop]),
            ("wrong-tool-name", [
                start,
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"other_tool\",\"input\":{}}}\n\n",
                toolDelta, toolStop, msgDeltaTool, msgStop
            ]),
            ("server-tool-use", [
                start,
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"t1\",\"name\":\"web_search\",\"input\":{}}}\n\n",
                toolDelta, toolStop, msgDeltaTool, msgStop
            ]),
            ("multiple-tool-use-blocks", [
                start, toolStart, toolDelta, toolStop,
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t2\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n",
                "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
                msgDeltaTool, msgStop
            ]),
            ("delta-without-open-block", [start, toolDelta, msgDeltaTool, msgStop]),
            ("delta-wrong-index", [
                start, toolStart,
                "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":9,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(escapedValid)}}\n\n",
                toolStop, msgDeltaTool, msgStop
            ]),
            ("malformed-json-frame", [start, "event: content_block_delta\ndata: {not-valid-json\n\n", msgStop])
        ]

        for (label, frames) in cases {
            let backend = AnthropicAPIBackend(
                configuration: makeEndpoint(),
                transport: AnthropicMockTransport { req, _ in Self.makeSSEStream(events: frames, url: req.url) },
                apiKeyProvider: { "sk-ant-ok" }
            )
            do {
                _ = try await collectEvents(
                    from: backend,
                    request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
                )
                XCTFail("Expected rejection for case '\(label)'")
            } catch let error as ProviderError {
                guard case .invalidStructuredOutput = error else {
                    XCTFail("Expected invalidStructuredOutput for '\(label)', got \(error)")
                    continue
                }
            }
        }
    }

    func testStreamTerminationCancelsInnerWorker() async throws {
        let streamTerminated = expectation(description: "upstream SSE stream terminated on consumer break")
        let decisionStart = #"{"mode":"done","replyText":"partial preview""#
        let escapedPartial = try String(data: JSONSerialization.data(withJSONObject: decisionStart, options: .fragmentsAllowed), encoding: .utf8)!
        let transport = AnthropicMockTransport { req, _ in
            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(Data("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5}}}\n\n".utf8))
                continuation.yield(Data("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n".utf8))
                continuation.yield(Data("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(escapedPartial)}}\n\n".utf8))
                let keeper = Task {
                    try? await Task.sleep(for: .seconds(10))
                    continuation.finish()
                }
                continuation.onTermination = { _ in
                    keeper.cancel()
                    streamTerminated.fulfill()
                }
            }
            return HTTPByteStreamResponse(statusCode: 200, headers: [:], url: req.url, chunks: chunks)
        }
        let backend = AnthropicAPIBackend(configuration: makeEndpoint(), transport: transport, apiKeyProvider: { "sk-ant-ok" })
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        var sawPreview = false
        for try await event in backend.decide(request: req, abortToken: .never) {
            if case .replyPreviewDelta = event {
                sawPreview = true
                break
            }
        }
        XCTAssertTrue(sawPreview)
        await fulfillment(of: [streamTerminated], timeout: 2.0)
    }

    func testStrictSSEEventOrderingRejectsEarlyAndDuplicateMessageDelta() async throws {
        let validJSON = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
        let escapedValid = try String(data: JSONSerialization.data(withJSONObject: validJSON, options: .fragmentsAllowed), encoding: .utf8)!
        let start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10}}}\n\n"
        let toolStart = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n"
        let toolDelta = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(escapedValid)}}\n\n"
        let toolStop = "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n"
        let textStart = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n"
        let textDelta = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}\n\n"
        let textStop = "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n"
        let msgDeltaTool = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n"
        let msgDeltaMax = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n"
        let msgStop = "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

        let cases: [(String, [String])] = [
            ("message-delta-before-tool-use", [start, msgDeltaTool, toolStart, toolDelta, toolStop, msgStop]),
            ("message-delta-before-tool-close", [start, toolStart, toolDelta, msgDeltaTool, toolStop, msgStop]),
            ("duplicate-message-delta-overwrite-stop-reason", [start, toolStart, toolDelta, toolStop, msgDeltaMax, msgDeltaTool, msgStop]),
            ("duplicate-message-delta-same-stop-reason", [start, toolStart, toolDelta, toolStop, msgDeltaTool, msgDeltaTool, msgStop]),
            ("content-block-start-after-message-delta", [start, toolStart, toolDelta, toolStop, msgDeltaTool, textStart, textStop, msgStop]),
            ("content-block-delta-after-message-delta", [start, toolStart, toolDelta, toolStop, msgDeltaTool, textDelta, msgStop]),
            ("content-block-stop-after-message-delta", [start, toolStart, toolDelta, toolStop, msgDeltaTool, toolStop, msgStop]),
            ("content-block-start-after-message-stop", [start, toolStart, toolDelta, toolStop, msgDeltaTool, msgStop, textStart]),
            ("content-block-delta-after-message-stop", [start, toolStart, toolDelta, toolStop, msgDeltaTool, msgStop, toolDelta]),
            ("content-block-stop-after-message-stop", [start, toolStart, toolDelta, toolStop, msgDeltaTool, msgStop, toolStop]),
            ("message-stop-without-message-delta", [start, toolStart, toolDelta, toolStop, msgStop])
        ]

        for (label, frames) in cases {
            let backend = AnthropicAPIBackend(
                configuration: makeEndpoint(),
                transport: AnthropicMockTransport { req, _ in Self.makeSSEStream(events: frames, url: req.url) },
                apiKeyProvider: { "sk-ant-ok" }
            )
            do {
                _ = try await collectEvents(
                    from: backend,
                    request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
                )
                XCTFail("Expected invalidStructuredOutput for '\(label)'")
            } catch let error as ProviderError {
                guard case .invalidStructuredOutput = error else {
                    XCTFail("Expected invalidStructuredOutput for '\(label)', got \(error)")
                    continue
                }
            }
        }
    }

    func testUsageTokenCountsRejectNegativeAndOverflow() async throws {
        let validJSON = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
        let escapedValid = try String(data: JSONSerialization.data(withJSONObject: validJSON, options: .fragmentsAllowed), encoding: .utf8)!
        let validStart = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10}}}\n\n"
        let toolStart = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n"
        let toolDelta = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(escapedValid)}}\n\n"
        let toolStop = "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n"
        let msgDeltaTool = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n"
        let msgStop = "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
        let maxInt = String(Int.max)

        let cases: [(String, [String])] = [
            ("start-overflow-plus-one", ["event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":\(maxInt),\"cache_creation_input_tokens\":1}}}\n\n", toolStart, toolDelta, toolStop, msgDeltaTool, msgStop]),
            ("start-overflow-double-max", ["event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":\(maxInt),\"cache_read_input_tokens\":\(maxInt)}}}\n\n", toolStart, toolDelta, toolStop, msgDeltaTool, msgStop]),
            ("start-negative-input", ["event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":-1}}}\n\n", toolStart, toolDelta, toolStop, msgDeltaTool, msgStop]),
            ("start-negative-cache-read", ["event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"cache_read_input_tokens\":-5}}}\n\n", toolStart, toolDelta, toolStop, msgDeltaTool, msgStop]),
            ("start-negative-output", ["event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"output_tokens\":-2}}}\n\n", toolStart, toolDelta, toolStop, msgDeltaTool, msgStop]),
            ("delta-overflow", [validStart, toolStart, toolDelta, toolStop, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"input_tokens\":\(maxInt),\"cache_creation_input_tokens\":1}}\n\n", msgStop]),
            ("delta-negative-output", [validStart, toolStart, toolDelta, toolStop, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":-1}}\n\n", msgStop])
        ]

        for (label, frames) in cases {
            let backend = AnthropicAPIBackend(
                configuration: makeEndpoint(),
                transport: AnthropicMockTransport { req, _ in Self.makeSSEStream(events: frames, url: req.url) },
                apiKeyProvider: { "sk-ant-ok" }
            )
            do {
                _ = try await collectEvents(
                    from: backend,
                    request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
                )
                XCTFail("Expected invalidStructuredOutput for '\(label)'")
            } catch let error as ProviderError {
                guard case .invalidStructuredOutput = error else {
                    XCTFail("Expected invalidStructuredOutput for '\(label)', got \(error)")
                    continue
                }
            }
        }
    }

    func testRound3_ConcurrentTurnsSerializeSingleFlightAndSupersede() async throws {
        let validJSON = #"{"mode":"done","replyText":"turn-c-ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: validJSON, options: .fragmentsAllowed), encoding: .utf8)!
        let turnAStarted = expectation(description: "turn A started")
        let releaseGate = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))
        let inFlight = OSAllocatedUnfairLock<Int>(initialState: 0)
        let maxInFlight = OSAllocatedUnfairLock<Int>(initialState: 0)
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backend = AnthropicAPIBackend(
            configuration: makeEndpoint(),
            transport: AnthropicMockTransport { req, _ in
                let idx = callIndex.withLock { v -> Int in let cur = v; v += 1; return cur }
                let nowActive = inFlight.withLock { v -> Int in v += 1; return v }
                maxInFlight.withLock { $0 = max($0, nowActive) }
                if idx == 0 {
                    turnAStarted.fulfill()
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let shouldResume = releaseGate.withLock { state -> Bool in
                            if state.released { return true }
                            state.cont = cont
                            return false
                        }
                        if shouldResume { cont.resume() }
                    }
                    inFlight.withLock { $0 -= 1 }
                    throw ProviderError.cancelled
                }
                inFlight.withLock { $0 -= 1 }
                return Self.makeSSEStream(events: [
                    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5}}}\n\n",
                    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n",
                    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(esc)}}\n\n",
                    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
                    "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n",
                    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
                ], url: req.url)
            },
            apiKeyProvider: { "sk-ant-ok" }
        )
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        @Sendable func runTurn() async throws -> [DecisionStreamEvent] {
            var events: [DecisionStreamEvent] = []
            for try await event in backend.decide(request: req, abortToken: .never) { events.append(event) }
            return events
        }
        let waitB = expectation(description: "turn B waiting on turn A")
        let waitC = expectation(description: "turn C waiting on turn A")
        let fulfilledTokens = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])
        await backend.setOnWaitingForPriorTurnForTesting { token in
            let isNew = fulfilledTokens.withLock { $0.insert(token).inserted }
            guard isNew else { return }
            if token == 2 { waitB.fulfill() } else if token == 3 { waitC.fulfill() }
        }
        let taskA = Task { try await runTurn() }
        await fulfillment(of: [turnAStarted], timeout: 2.0)
        let taskB = Task { try await runTurn() }
        await fulfillment(of: [waitB], timeout: 2.0)
        let taskC = Task { try await runTurn() }
        await fulfillment(of: [waitC], timeout: 2.0)
        let contToResume = releaseGate.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            let c = state.cont; state.cont = nil; return c
        }
        contToResume?.resume()

        do { _ = try await taskA.value; XCTFail("Expected A cancelled") } catch let err as ProviderError { XCTAssertEqual(err, .cancelled) }
        do { _ = try await taskB.value; XCTFail("Expected B cancelled") } catch let err as ProviderError { XCTAssertEqual(err, .cancelled) }
        let eventsC = try await taskC.value
        guard case .completed(let d, _)? = eventsC.last else { return XCTFail("Expected C completed") }
        XCTAssertEqual(d.replyText, "turn-c-ok")
        XCTAssertEqual(maxInFlight.withLock { $0 }, 1)
        XCTAssertEqual(callIndex.withLock { $0 }, 2)
        await backend.cancelActiveTurn()
    }

    func testRound4_CancelActiveTurnDoesNotCancelNewerTurn() async throws {
        let validJSON = #"{"mode":"done","replyText":"turn-d-ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: validJSON, options: .fragmentsAllowed), encoding: .utf8)!
        let turnAStarted = expectation(description: "turn A started")
        let turnACancelled = expectation(description: "cancelActiveTurn cancelled turn A")
        let turnDWaiting = expectation(description: "turn D waiting on turn A")
        let releaseA = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backend = AnthropicAPIBackend(
            configuration: makeEndpoint(),
            transport: AnthropicMockTransport { req, _ in
                let idx = callIndex.withLock { v -> Int in let cur = v; v += 1; return cur }
                if idx == 0 {
                    turnAStarted.fulfill()
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            let go = releaseA.withLock { s -> Bool in if s.released { return true }; s.cont = cont; return false }
                            if go { cont.resume() }
                        }
                    } onCancel: { turnACancelled.fulfill() }
                    throw ProviderError.cancelled
                }
                return Self.makeSSEStream(events: [
                    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5}}}\n\n",
                    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"emit_step_decision\",\"input\":{}}}\n\n",
                    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(esc)}}\n\n",
                    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
                    "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n",
                    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
                ], url: req.url)
            },
            apiKeyProvider: { "sk-ant-ok" }
        )
        let fulfilled = OSAllocatedUnfairLock<Bool>(initialState: false)
        await backend.setOnWaitingForPriorTurnForTesting { _ in
            if fulfilled.withLock({ let old = $0; $0 = true; return !old }) { turnDWaiting.fulfill() }
        }
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        @Sendable func runTurn() async throws -> [DecisionStreamEvent] {
            var events: [DecisionStreamEvent] = []
            for try await event in backend.decide(request: req, abortToken: .never) { events.append(event) }
            return events
        }
        let taskA = Task { try await runTurn() }
        await fulfillment(of: [turnAStarted], timeout: 2.0)
        let cancelTask = Task { await backend.cancelActiveTurn() }
        await fulfillment(of: [turnACancelled], timeout: 2.0)
        let taskD = Task { try await runTurn() }
        await fulfillment(of: [turnDWaiting], timeout: 2.0)
        releaseA.withLock { s -> CheckedContinuation<Void, Never>? in s.released = true; let c = s.cont; s.cont = nil; return c }?.resume()

        await cancelTask.value
        do { _ = try await taskA.value; XCTFail("Expected A cancelled") } catch let err as ProviderError { XCTAssertEqual(err, .cancelled) }
        let eventsD = try await taskD.value
        guard case .completed(let d, _)? = eventsD.last else { return XCTFail("Expected D completed") }
        XCTAssertEqual(d.replyText, "turn-d-ok")
    }
}
