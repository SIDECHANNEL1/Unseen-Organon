import Foundation
import os
import Security
import SkydiveCore
@testable import SkydiveProviders
import XCTest

private final class GeminiMockTransport: HTTPTransport, Sendable {
    private let lock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let sendHandler: @Sendable (URLRequest) async throws -> HTTPResponseData
    private let streamHandler: @Sendable (URLRequest) async throws -> HTTPByteStreamResponse

    init(
        sendHandler: @escaping @Sendable (URLRequest) async throws -> HTTPResponseData = { req in
            HTTPResponseData(statusCode: 200, headers: [:], body: Data(), url: req.url)
        },
        streamHandler: @escaping @Sendable (URLRequest) async throws -> HTTPByteStreamResponse = { req in
            HTTPByteStreamResponse(
                statusCode: 200,
                headers: [:],
                url: req.url,
                chunks: AsyncThrowingStream { $0.finish() }
            )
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

private struct SendableSecKey: @unchecked Sendable {
    let value: SecKey
}

final class GeminiVertexBackendTests: XCTestCase {
    private func makeEndpoint(baseURL: String = "", model: String = "gemini-2.5-flash") -> EndpointConfiguration {
        EndpointConfiguration(
            displayName: "Gemini",
            preset: .openAICompatibleCustom,
            baseURLString: baseURL,
            apiStyle: .chatCompletions,
            modelIdentifier: model
        )
    }

    private static func makeSSEStream(lines: [String], statusCode: Int = 200, headers: [String: String] = [:], url: URL?) -> HTTPByteStreamResponse {
        HTTPByteStreamResponse(
            statusCode: statusCode,
            headers: headers,
            url: url,
            chunks: AsyncThrowingStream { continuation in
                for line in lines {
                    continuation.yield(Data(line.utf8))
                }
                continuation.finish()
            }
        )
    }

    private func collectEvents(from backend: GeminiVertexBackend, request: DecisionRequest) async throws -> [DecisionStreamEvent] {
        var events: [DecisionStreamEvent] = []
        for try await event in backend.decide(request: request, abortToken: .never) {
            events.append(event)
        }
        return events
    }

    private func assertNoForbiddenGeminiSchemaKeys(_ node: Any, path: String = "$", isPropertyMap: Bool = false) {
        if let dict = node as? [String: Any] {
            if !isPropertyMap {
                XCTAssertNil(dict["additionalProperties"], "additionalProperties must be stripped at \(path)")
                XCTAssertNil(dict["$schema"], "$schema must be stripped at \(path)")
                if let typeVal = dict["type"] {
                    if let typeString = typeVal as? String {
                        XCTAssertNotEqual(typeString.lowercased(), "null", "type=null must be converted to nullable at \(path)")
                        XCTAssertEqual(typeString, typeString.uppercased(), "type must be uppercase at \(path)")
                    } else {
                        XCTFail("type must be a single uppercase string at \(path), got \(typeVal)")
                    }
                }
            }
            for (k, v) in dict {
                assertNoForbiddenGeminiSchemaKeys(v, path: "\(path).\(k)", isPropertyMap: !isPropertyMap && k == "properties")
            }
        } else if let arr = node as? [Any] {
            for (idx, item) in arr.enumerated() {
                assertNoForbiddenGeminiSchemaKeys(item, path: "\(path)[\(idx)]", isPropertyMap: false)
            }
        }
    }

    func testAIStudioHeaderOnlyAuthSchemaConversionAndSSE() async throws {
        let json1 = #"{"mode":"done","replyText":"Ready "#
        let json2 = #"now.","annotations":null,"action":null}"#
        let esc1 = try String(data: JSONSerialization.data(withJSONObject: json1, options: .fragmentsAllowed), encoding: .utf8)!
        let esc2 = try String(data: JSONSerialization.data(withJSONObject: json2, options: .fragmentsAllowed), encoding: .utf8)!

        let sseLines = [
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc1)}]}}],\"usageMetadata\":{\"promptTokenCount\":99}}\n\n",
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc2)}]},\"finishReason\":\"STOP\"}]}\n\n"
        ]

        let transport = GeminiMockTransport(streamHandler: { req in
            Self.makeSSEStream(lines: sseLines, url: req.url)
        })
        let apiKey = "AIzaSy-TEST-KEY-NEVER-IN-QUERY"
        let endpoint = makeEndpoint()
        let backend = GeminiVertexBackend(
            configuration: endpoint,
            authMode: .aiStudioAPIKey,
            speedTier: .fastest,
            transport: transport,
            apiKeyProvider: { apiKey }
        )

        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .ready)
        let caps = await backend.capabilities()
        XCTAssertFalse(caps.allowsConcurrentTurns)
        let adcSummary = try await backend.vertexADCStatusSummary()
        XCTAssertNil(adcSummary)

        let badge = await backend.provenance(activeCustomRuleCount: 1, imageAttached: true)
        XCTAssertEqual(badge.brainLabel, "Gemini AI Studio (gemini-2.5-flash) -> generativelanguage.googleapis.com")
        XCTAssertEqual(badge.payerLabel, "User API Key")
        XCTAssertTrue(badge.transmitsExternally)

        let png = Data([0x89, 0x50, 0x4E, 0x47, 0xAA])
        let events = try await collectEvents(
            from: backend,
            request: DecisionRequest(
                snapshotEpoch: 1,
                payload: PromptPayload(systemContract: "s", userUtterance: "hi", roiImagePNG: png)
            )
        )
        var preview = ""
        var decision: StepDecision?
        var tokens: Int?
        for event in events {
            switch event {
            case .replyPreviewDelta(let d): preview.append(d)
            case .completed(let dec, let t): decision = dec; tokens = t
            }
        }
        XCTAssertEqual(preview, "Ready now.")
        XCTAssertEqual(decision?.mode, .done)
        XCTAssertEqual(tokens, 99)

        let req = try XCTUnwrap(transport.recordedRequests.first)
        let urlString = try XCTUnwrap(req.url?.absoluteString)
        XCTAssertEqual(urlString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
        XCTAssertFalse(urlString.contains(apiKey))
        XCTAssertFalse(urlString.contains("key="))
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), apiKey)

        let bodyObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
        let genConfig = try XCTUnwrap(bodyObj["generationConfig"] as? [String: Any])
        XCTAssertEqual(genConfig["responseMimeType"] as? String, "application/json")
        let thinking = try XCTUnwrap(genConfig["thinkingConfig"] as? [String: Int])
        XCTAssertEqual(thinking["thinkingBudget"], 0)
        assertNoForbiddenGeminiSchemaKeys(try XCTUnwrap(genConfig["responseSchema"]))

        let contents = try XCTUnwrap(bodyObj["contents"] as? [[String: Any]])
        let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
        let inlinePart = try XCTUnwrap(parts.first { $0["inlineData"] != nil })
        let inlineData = try XCTUnwrap(inlinePart["inlineData"] as? [String: String])
        XCTAssertEqual(inlineData["mimeType"], "image/png")
        XCTAssertEqual(inlineData["data"], png.base64EncodedString())
    }

    func testVertexADCAuthorizedUserLazyReadInMemoryCacheAndZeroDiskWrites() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-adc-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let adcURL = dir.appendingPathComponent("adc.json")

        let transport = GeminiMockTransport(
            sendHandler: { req in
                XCTAssertEqual(req.url?.absoluteString, "https://oauth2.googleapis.com/token")
                let body = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
                XCTAssertTrue(body.contains("grant_type=refresh_token"))
                XCTAssertTrue(body.contains("refresh_token=rt-secret-xyz"))
                let json = #"{"access_token":"ya29.in-memory-token","expires_in":3600,"scope":"https://www.googleapis.com/auth/cloud-platform"}"#
                return HTTPResponseData(statusCode: 200, body: Data(json.utf8), url: req.url)
            },
            streamHandler: { req in
                let raw = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
                let esc = try String(data: JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed), encoding: .utf8)!
                return Self.makeSSEStream(
                    lines: ["data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n"],
                    url: req.url
                )
            }
        )

        // Init MUST NOT touch disk even though adcURL does not exist yet.
        let adcClient = GoogleADCAuthClient(transport: transport, adcFileURLOverride: adcURL)
        let backend = GeminiVertexBackend(
            configuration: makeEndpoint(model: "gemini-2.5-pro"),
            authMode: .vertexAIADC(projectID: "my-gcp-proj", location: "us-central1"),
            speedTier: .standard,
            transport: transport,
            adcClient: adcClient
        )

        let adcJSON: [String: Any] = [
            "type": "authorized_user",
            "client_id": "cid-123",
            "client_secret": "csec-456",
            "refresh_token": "rt-secret-xyz",
            "quota_project_id": "quota-proj-9",
            "account": "dev@example.com"
        ]
        try JSONSerialization.data(withJSONObject: adcJSON).write(to: adcURL)
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()

        let maybeStatus = try await backend.vertexADCStatusSummary()
        let status = try XCTUnwrap(maybeStatus)
        XCTAssertEqual(status.projectID, "my-gcp-proj")
        XCTAssertEqual(status.location, "us-central1")
        XCTAssertEqual(status.credentialType, "authorized_user")
        XCTAssertEqual(status.principalHint, "dev@example.com")
        XCTAssertTrue(status.billingProjectNotice.contains("GCP Billing (Quota: quota-proj-9 / Resource: my-gcp-proj)"))

        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        _ = try await collectEvents(from: backend, request: req)
        _ = try await collectEvents(from: backend, request: req)

        let filesAfter = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(filesBefore, filesAfter)

        let tokenRequests = transport.recordedRequests.filter { $0.url?.host == "oauth2.googleapis.com" }
        XCTAssertEqual(tokenRequests.count, 1)

        let vertexRequests = transport.recordedRequests.filter { $0.url?.host == "us-central1-aiplatform.googleapis.com" }
        XCTAssertEqual(vertexRequests.count, 2)
        let firstVertex = try XCTUnwrap(vertexRequests.first)
        XCTAssertEqual(firstVertex.url?.absoluteString, "https://us-central1-aiplatform.googleapis.com/v1/projects/my-gcp-proj/locations/us-central1/publishers/google/models/gemini-2.5-pro:streamGenerateContent?alt=sse")
        XCTAssertEqual(firstVertex.value(forHTTPHeaderField: "Authorization"), "Bearer ya29.in-memory-token")
        XCTAssertEqual(firstVertex.value(forHTTPHeaderField: "x-goog-user-project"), "quota-proj-9")
        let bodyObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(firstVertex.httpBody)) as? [String: Any])
        let thinking = try XCTUnwrap((bodyObj["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Int])
        XCTAssertEqual(thinking["thinkingBudget"], 1_024)

        let badge = await backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(badge.brainLabel, "Vertex AI (my-gcp-proj/us-central1) (gemini-2.5-pro) -> us-central1-aiplatform.googleapis.com")
        XCTAssertEqual(badge.payerLabel, "GCP Billing (Quota: quota-proj-9 / Resource: my-gcp-proj)")
        XCTAssertTrue(badge.transmitsExternally)
    }

    func testVertexADCServiceAccountRS256JWTExchange() async throws {
        var keyErr: Unmanaged<CFError>?
        let keyParams: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048
        ]
        guard let privateKey = SecKeyCreateRandomKey(keyParams as CFDictionary, &keyErr),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let pkcs1Data = SecKeyCopyExternalRepresentation(privateKey, &keyErr) as Data? else {
            return XCTFail("Failed to generate ephemeral RSA key pair")
        }

        let pkcs8DER = wrapPKCS1InPKCS8(pkcs1Data)
        let pem = "-----BEGIN PRIVATE KEY-----\n\(pkcs8DER.base64EncodedString())\n-----END PRIVATE KEY-----\n"

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-sa-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let adcURL = dir.appendingPathComponent("sa.json")
        let saJSON: [String: Any] = [
            "type": "service_account",
            "project_id": "sa-proj",
            "client_email": "bot@sa-proj.iam.gserviceaccount.com",
            "private_key": pem,
            "token_uri": "https://oauth2.googleapis.com/token"
        ]
        try JSONSerialization.data(withJSONObject: saJSON).write(to: adcURL)

        let sendablePublicKey = SendableSecKey(value: publicKey)
        let transport = GeminiMockTransport(sendHandler: { req in
            let form = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
            let assertion = form.split(separator: "&")
                .first { $0.hasPrefix("assertion=") }
                .map { String($0.dropFirst("assertion=".count)).removingPercentEncoding ?? "" } ?? ""
            let parts = assertion.split(separator: ".").map(String.init)
            XCTAssertEqual(parts.count, 3)
            if parts.count == 3 {
                let signingInput = "\(parts[0]).\(parts[1])"
                let sig = Self.base64URLDecode(parts[2])
                XCTAssertTrue(SecKeyVerifySignature(sendablePublicKey.value, .rsaSignatureMessagePKCS1v15SHA256, Data(signingInput.utf8) as CFData, sig as CFData, nil))
            }
            let json = #"{"access_token":"ya29.sa-token","expires_in":3600}"#
            return HTTPResponseData(statusCode: 200, body: Data(json.utf8), url: req.url)
        })

        let client = GoogleADCAuthClient(transport: transport, adcFileURLOverride: adcURL)
        let token = try await client.resolveAccessToken()
        XCTAssertEqual(token.accessToken, "ya29.sa-token")
        XCTAssertEqual(token.resolvedScopes, [GoogleADCAuthClient.cloudPlatformScope])
        XCTAssertEqual(token.principalHint, "bot@sa-proj.iam.gserviceaccount.com")
    }

    func testADCSymlinkAndOversizedFileRejected() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-adc-sec-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("real.json")
        try Data(#"{"type":"authorized_user","client_id":"a","client_secret":"b","refresh_token":"c"}"#.utf8).write(to: target)
        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let symlinkClient = GoogleADCAuthClient(transport: GeminiMockTransport(), adcFileURLOverride: link)
        do {
            _ = try await symlinkClient.resolveAccessToken()
            XCTFail("Expected symlink rejection")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .authRequired)
        }

        let big = dir.appendingPathComponent("big.json")
        try Data(repeating: 0x41, count: GoogleADCAuthClient.maxADCFileBytes + 16).write(to: big)
        let bigClient = GoogleADCAuthClient(transport: GeminiMockTransport(), adcFileURLOverride: big)
        do {
            _ = try await bigClient.resolveAccessToken()
            XCTFail("Expected oversized ADC rejection")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .authRequired)
        }
    }

    func testErrorsRedirectRefusalAndResourceExhausted() async throws {
        let redirectBackend = GeminiVertexBackend(
            configuration: makeEndpoint(),
            authMode: .aiStudioAPIKey,
            transport: GeminiMockTransport(streamHandler: { req in
                Self.makeSSEStream(lines: [], statusCode: 307, headers: ["Location": "https://other.example.net/x"], url: req.url)
            }),
            apiKeyProvider: { "k" }
        )
        do {
            _ = try await collectEvents(from: redirectBackend, request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")))
            XCTFail("Expected redirect refusal")
        } catch let error as ProviderError {
            guard case .crossOriginRedirectRefused = error else { return XCTFail("Unexpected: \(error)") }
        }

        let authBackend = GeminiVertexBackend(
            configuration: makeEndpoint(),
            authMode: .aiStudioAPIKey,
            transport: GeminiMockTransport(streamHandler: { req in Self.makeSSEStream(lines: [], statusCode: 403, url: req.url) }),
            apiKeyProvider: { "k" }
        )
        do {
            _ = try await collectEvents(from: authBackend, request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")))
            XCTFail("Expected authRequired")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .authRequired)
        }

        let quotaBackend = GeminiVertexBackend(
            configuration: makeEndpoint(),
            authMode: .aiStudioAPIKey,
            transport: GeminiMockTransport(streamHandler: { req in
                Self.makeSSEStream(lines: ["data: {\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"Quota\"}}\n\n"], url: req.url)
            }),
            apiKeyProvider: { "k" }
        )
        do {
            _ = try await collectEvents(from: quotaBackend, request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")))
            XCTFail("Expected quotaOrRateLimited")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: nil))
        }
    }

    func testVertexExternalBaseURLAndInvalidLocationFailClosedBeforeADC() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-vertex-pin-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        // ADC file intentionally points to a valid file so any read would have succeeded or hit OAuth.
        let adcURL = dir.appendingPathComponent("adc.json")
        try Data(#"{"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r"}"#.utf8).write(to: adcURL)

        let transport = GeminiMockTransport()
        let adcClient = GoogleADCAuthClient(transport: transport, adcFileURLOverride: adcURL)
        let badConfigs: [(String, String)] = [
            ("https://proxy.attacker.example", "us-central1"),
            ("https://us-central1-aiplatform.googleapis.com:8443", "us-central1"),
            ("http://us-central1-aiplatform.googleapis.com", "us-central1"),
            ("https://europe-west1-aiplatform.googleapis.com", "us-central1"),
            ("", "US-CENTRAL1"),
            ("", "us_central1")
        ]
        for (baseURL, loc) in badConfigs {
            let backend = GeminiVertexBackend(
                configuration: makeEndpoint(baseURL: baseURL, model: "gemini-2.5-pro"),
                authMode: .vertexAIADC(projectID: "proj-1", location: loc),
                transport: transport,
                adcClient: adcClient
            )
            let readiness = await backend.probeReadiness()
            guard case .networkError = readiness else {
                XCTFail("Expected networkError for (\(baseURL), \(loc)), got \(readiness)")
                continue
            }
            do {
                _ = try await collectEvents(from: backend, request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")))
                XCTFail("Expected failure for (\(baseURL), \(loc))")
            } catch let error as ProviderError {
                guard case .networkError = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        XCTAssertTrue(transport.recordedRequests.isEmpty)

        // Exact matching Google origin and "global" succeed.
        XCTAssertEqual(
            GeminiVertexBackend.resolveOrigin(
                authMode: .vertexAIADC(projectID: "p", location: "us-central1"),
                configuration: makeEndpoint(baseURL: "https://us-central1-aiplatform.googleapis.com")
            ),
            CanonicalOrigin(scheme: "https", host: "us-central1-aiplatform.googleapis.com", port: 443)
        )
        XCTAssertEqual(
            GeminiVertexBackend.resolveOrigin(
                authMode: .vertexAIADC(projectID: "p", location: "global"),
                configuration: makeEndpoint(baseURL: "https://aiplatform.googleapis.com")
            ),
            CanonicalOrigin(scheme: "https", host: "aiplatform.googleapis.com", port: 443)
        )
    }

    func testADCAncestorDirectorySymlinkRejected() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-adc-anc-\(UUID().uuidString.lowercased())", isDirectory: true)
        let realTarget = root.appendingPathComponent("real-gcloud", isDirectory: true)
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let dotConfig = fakeHome.appendingPathComponent(".config", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: dotConfig, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"type":"authorized_user","client_id":"a","client_secret":"b","refresh_token":"c"}"#.utf8)
            .write(to: realTarget.appendingPathComponent("application_default_credentials.json"))

        // Symlink .config/gcloud -> real-gcloud
        try FileManager.default.createSymbolicLink(at: dotConfig.appendingPathComponent("gcloud"), withDestinationURL: realTarget)
        let transport = GeminiMockTransport()
        let client1 = GoogleADCAuthClient(transport: transport, environment: [:], homeDirectory: fakeHome)
        do {
            _ = try await client1.inspectStatus(projectID: "p", location: "us-central1")
            XCTFail("Expected authRequired for symlinked gcloud dir")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        do {
            _ = try await client1.resolveAccessToken()
            XCTFail("Expected authRequired for symlinked gcloud dir")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }

        // Symlink .config -> real-config
        let fakeHome2 = root.appendingPathComponent("home2", isDirectory: true)
        let realConfig = root.appendingPathComponent("real-config", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome2, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: realConfig.appendingPathComponent("gcloud"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(#"{"type":"authorized_user","client_id":"a","client_secret":"b","refresh_token":"c"}"#.utf8)
            .write(to: realConfig.appendingPathComponent("gcloud/application_default_credentials.json"))
        try FileManager.default.createSymbolicLink(at: fakeHome2.appendingPathComponent(".config"), withDestinationURL: realConfig)
        let client2 = GoogleADCAuthClient(transport: transport, environment: [:], homeDirectory: fakeHome2)
        do {
            _ = try await client2.resolveAccessToken()
            XCTFail("Expected authRequired for symlinked .config dir")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testGeminiRequiresSingleCandidateAndTerminalSTOPFinishReason() async throws {
        let validText = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: validText, options: .fragmentsAllowed), encoding: .utf8)!
        let badStreams: [(String, [String])] = [
            ("safety", ["data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"SAFETY\"}]}\n\n"]),
            ("max-tokens", ["data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"MAX_TOKENS\"}]}\n\n"]),
            ("recitation", ["data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"RECITATION\"}]}\n\n"]),
            ("other", ["data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"OTHER\"}]}\n\n"]),
            ("missing-finish-reason", ["data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]}}]}\n\n"]),
            ("zero-candidates", ["data: {\"candidates\":[]}\n\n"]),
            ("two-candidates", ["data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"},{\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n"]),
            ("malformed-frame", ["data: {not-json\n\n"])
        ]
        for (label, lines) in badStreams {
            let backend = GeminiVertexBackend(
                configuration: makeEndpoint(),
                authMode: .aiStudioAPIKey,
                transport: GeminiMockTransport(streamHandler: { req in Self.makeSSEStream(lines: lines, url: req.url) }),
                apiKeyProvider: { "k" }
            )
            do {
                _ = try await collectEvents(from: backend, request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")))
                XCTFail("Expected invalidStructuredOutput for \(label)")
            } catch let error as ProviderError {
                guard case .invalidStructuredOutput = error else {
                    XCTFail("Expected invalidStructuredOutput for \(label), got \(error)")
                    continue
                }
            }
        }
    }

    func testADCOAuthErrorNeverLeaksResponseBodySecrets() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-adc-err-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let adcURL = dir.appendingPathComponent("adc.json")
        try Data(#"{"type":"authorized_user","client_id":"cid","client_secret":"csec","refresh_token":"rt"}"#.utf8).write(to: adcURL)

        let secret = "super-secret-oauth-body-token-987654"
        let cases: [(Int, String)] = [
            (200, "not-json-\(secret)"),
            (200, "{\"expires_in\":3600,\"debug\":\"\(secret)\"}"),
            (400, "{\"error\":\"invalid_grant\",\"leak\":\"\(secret)\"}"),
            (500, "upstream failure \(secret)")
        ]
        for (status, body) in cases {
            let client = GoogleADCAuthClient(
                transport: GeminiMockTransport(sendHandler: { req in
                    HTTPResponseData(statusCode: status, body: Data(body.utf8), url: req.url)
                }),
                adcFileURLOverride: adcURL
            )
            do {
                _ = try await client.resolveAccessToken()
                XCTFail("Expected error for HTTP \(status)")
            } catch let error as ProviderError {
                guard case .networkError(let msg) = error else { return XCTFail("Unexpected: \(error)") }
                XCTAssertFalse(msg.contains(secret), "OAuth error leaked response fragment: \(msg)")
                XCTAssertFalse(msg.contains("invalid_grant"))
            }
        }
    }

    func testADCCredentialFingerprintInvalidatesCachedTokenOnChange() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-adc-fp-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let adcURL = dir.appendingPathComponent("adc.json")
        try Data(#"{"type":"authorized_user","client_id":"c1","client_secret":"s1","refresh_token":"rt-1","account":"a@example.com"}"#.utf8).write(to: adcURL)

        let counter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let transport = GeminiMockTransport(sendHandler: { req in
            let n = counter.withLock { v -> Int in v += 1; return v }
            return HTTPResponseData(statusCode: 200, body: Data("{\"access_token\":\"tok-\(n)\",\"expires_in\":3600}".utf8), url: req.url)
        })
        let client = GoogleADCAuthClient(transport: transport, adcFileURLOverride: adcURL)
        let t1 = try await client.resolveAccessToken()
        let t2 = try await client.resolveAccessToken()
        XCTAssertEqual(t1.accessToken, "tok-1")
        XCTAssertEqual(t2.accessToken, "tok-1")
        XCTAssertEqual(transport.recordedRequests.count, 1)

        // Mutate credential file and inspectStatus before next resolveAccessToken.
        try Data(#"{"type":"authorized_user","client_id":"c2","client_secret":"s2","refresh_token":"rt-2","account":"b@example.com"}"#.utf8).write(to: adcURL)
        let status = try await client.inspectStatus(projectID: "p", location: "us-central1")
        XCTAssertEqual(status.principalHint, "b@example.com")
        let t3 = try await client.resolveAccessToken()
        XCTAssertEqual(t3.accessToken, "tok-2")
        XCTAssertEqual(transport.recordedRequests.count, 2)

        // Removing the ADC file must invalidate cache and fail closed.
        try FileManager.default.removeItem(at: adcURL)
        do {
            _ = try await client.resolveAccessToken()
            XCTFail("Expected authRequired after ADC removal")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .authRequired)
        }
    }

    func testPKCS8DERParserRejectsOutOfBoundsAndTrailingBytes() {
        let validAlgID = derNode(0x30, [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        let validKey = derNode(0x04, [0x30, 0x03, 0x02, 0x01, 0x05])
        let validVersion: [UInt8] = [0x02, 0x01, 0x00]

        let validDER = Data(derNode(0x30, validVersion + validAlgID + validKey))
        XCTAssertNoThrow(try GoogleADCAuthClient.unwrapPKCS8RSAPrivateKey(validDER))

        let badCases: [(String, [UInt8])] = [
            ("trailing-after-outer", derNode(0x30, validVersion + validAlgID + validKey) + [0x00]),
            ("trailing-inside-outer", derNode(0x30, validVersion + validAlgID + validKey + [0x05, 0x00])),
            ("trailing-inside-algseq", derNode(0x30, validVersion + derNode(0x30, [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00, 0x05, 0x00]) + validKey)),
            ("child-length-past-parent-end", derNode(0x30, validVersion + validAlgID + [0x04, 0x40, 0x01, 0x02]) + Array(repeating: 0xAA, count: 80)),
            ("indefinite-length", [0x30, 0x80] + validVersion + validAlgID + validKey + [0x00, 0x00]),
            ("non-canonical-long-length", [0x30, 0x81, 0x05, 0x02, 0x01, 0x00, 0x05, 0x00]),
            ("nonzero-version", derNode(0x30, [0x02, 0x01, 0x01] + validAlgID + validKey))
        ]
        for (label, bytes) in badCases {
            XCTAssertThrowsError(try GoogleADCAuthClient.unwrapPKCS8RSAPrivateKey(Data(bytes)), "Expected rejection for \(label)")
        }
    }

    func testStreamTerminationCancelsInnerWorker() async throws {
        let streamTerminated = expectation(description: "Gemini upstream stream terminated")
        let partial = #"{"mode":"done","replyText":"partial""#
        let esc = try String(data: JSONSerialization.data(withJSONObject: partial, options: .fragmentsAllowed), encoding: .utf8)!
        let transport = GeminiMockTransport(streamHandler: { req in
            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(Data("data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]}}]}\n\n".utf8))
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
        })
        let backend = GeminiVertexBackend(configuration: makeEndpoint(), authMode: .aiStudioAPIKey, transport: transport, apiKeyProvider: { "k" })
        var sawPreview = false
        for try await event in backend.decide(request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")), abortToken: .never) {
            if case .replyPreviewDelta = event {
                sawPreview = true
                break
            }
        }
        XCTAssertTrue(sawPreview)
        await fulfillment(of: [streamTerminated], timeout: 2.0)
    }

    func testVertexADCStatusSummaryValidatesOriginAndLocationBeforeReadingADC() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-vertex-status-pin-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let validADC = dir.appendingPathComponent("adc.json")
        try Data(#"{"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r"}"#.utf8).write(to: validADC)
        let missingADC = dir.appendingPathComponent("missing.json")
        let fifoADC = dir.appendingPathComponent("adc.fifo")
        XCTAssertEqual(Darwin.mkfifo(fifoADC.path, 0o600), 0)

        let transport = GeminiMockTransport()
        let badConfigs: [(String, String)] = [
            ("https://proxy.attacker.example", "us-central1"),
            ("https://us-central1-aiplatform.googleapis.com:8443", "us-central1"),
            ("http://us-central1-aiplatform.googleapis.com", "us-central1"),
            ("https://europe-west1-aiplatform.googleapis.com", "us-central1"),
            ("https://us-central1-aiplatform.googleapis.com?evil=1", "us-central1"),
            ("https://user@us-central1-aiplatform.googleapis.com", "us-central1"),
            ("", "US-CENTRAL1"),
            ("", "us_central1")
        ]

        for adcURL in [validADC, missingADC, fifoADC] {
            let adcClient = GoogleADCAuthClient(transport: transport, adcFileURLOverride: adcURL)
            for (baseURL, loc) in badConfigs {
                let backend = GeminiVertexBackend(
                    configuration: makeEndpoint(baseURL: baseURL, model: "gemini-2.5-pro"),
                    authMode: .vertexAIADC(projectID: "proj-1", location: loc),
                    transport: transport,
                    adcClient: adcClient
                )
                do {
                    _ = try await backend.vertexADCStatusSummary()
                    XCTFail("Expected networkError for (\(baseURL), \(loc)) with \(adcURL.lastPathComponent)")
                } catch let error as ProviderError {
                    guard case .networkError = error else {
                        XCTFail("Expected networkError (zero ADC read), got \(error) for (\(baseURL), \(loc))")
                        continue
                    }
                }
            }
        }
        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testGeminiRejectsPostSTOPPartsDuplicateFinishReasonAndCandidateIndexMismatch() async throws {
        let validText = #"{"mode":"done","replyText":"ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: validText, options: .fragmentsAllowed), encoding: .utf8)!
        let badStreams: [(String, [String])] = [
            ("text-after-stop", [
                "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n",
                "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\"extra\"}]}}]}\n\n"
            ]),
            ("nontext-part-after-stop", [
                "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n",
                "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"inlineData\":{}}]}}]}\n\n"
            ]),
            ("duplicate-stop-reason", [
                "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n",
                "data: {\"candidates\":[{\"index\":0,\"finishReason\":\"STOP\"}]}\n\n"
            ]),
            ("extra-safety-after-stop", [
                "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n",
                "data: {\"candidates\":[{\"index\":0,\"finishReason\":\"SAFETY\"}]}\n\n"
            ]),
            ("index-mismatch-0-to-1", [
                "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]}}]}\n\n",
                "data: {\"candidates\":[{\"index\":1,\"finishReason\":\"STOP\"}]}\n\n"
            ]),
            ("index-omitted-then-1", [
                "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\(esc)}]}}]}\n\n",
                "data: {\"candidates\":[{\"index\":1,\"finishReason\":\"STOP\"}]}\n\n"
            ]),
            ("index-mismatch-1-to-0", [
                "data: {\"candidates\":[{\"index\":1,\"content\":{\"parts\":[{\"text\":\(esc)}]}}]}\n\n",
                "data: {\"candidates\":[{\"index\":0,\"finishReason\":\"STOP\"}]}\n\n"
            ]),
            ("negative-index", [
                "data: {\"candidates\":[{\"index\":-1,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n"
            ]),
            ("bool-index", [
                "data: {\"candidates\":[{\"index\":true,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n"
            ])
        ]
        for (label, lines) in badStreams {
            let backend = GeminiVertexBackend(
                configuration: makeEndpoint(),
                authMode: .aiStudioAPIKey,
                transport: GeminiMockTransport(streamHandler: { req in Self.makeSSEStream(lines: lines, url: req.url) }),
                apiKeyProvider: { "k" }
            )
            do {
                _ = try await collectEvents(from: backend, request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")))
                XCTFail("Expected invalidStructuredOutput for \(label)")
            } catch let error as ProviderError {
                guard case .invalidStructuredOutput = error else {
                    XCTFail("Expected invalidStructuredOutput for \(label), got \(error)")
                    continue
                }
            }
        }

        // Trailing usageMetadata-only frame after STOP remains valid.
        let validBackend = GeminiVertexBackend(
            configuration: makeEndpoint(),
            authMode: .aiStudioAPIKey,
            transport: GeminiMockTransport(streamHandler: { req in
                Self.makeSSEStream(lines: [
                    "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n",
                    "data: {\"usageMetadata\":{\"promptTokenCount\":42}}\n\n"
                ], url: req.url)
            }),
            apiKeyProvider: { "k" }
        )
        let events = try await collectEvents(from: validBackend, request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")))
        var completedTokens: Int?
        for event in events { if case .completed(_, let tokens) = event { completedTokens = tokens } }
        XCTAssertEqual(completedTokens, 42)
    }

    func testADCFIFOLeafRejectedWithoutBlocking() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-adc-fifo-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let fifoURL = dir.appendingPathComponent("adc.fifo")
        XCTAssertEqual(Darwin.mkfifo(fifoURL.path, 0o600), 0)
        let transport = GeminiMockTransport()
        let client = GoogleADCAuthClient(transport: transport, adcFileURLOverride: fifoURL)
        do {
            _ = try await client.inspectStatus(projectID: "p", location: "us-central1")
            XCTFail("Expected authRequired for FIFO inspectStatus")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        do {
            _ = try await client.resolveAccessToken()
            XCTFail("Expected authRequired for FIFO resolveAccessToken")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testADCMutationOrRemovalMidOAuthFailsClosedWithoutCaching() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-adc-race-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let adcURL = dir.appendingPathComponent("adc.json")
        try Data(#"{"type":"authorized_user","client_id":"c1","client_secret":"s1","refresh_token":"rt-1"}"#.utf8).write(to: adcURL)
        let callCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let transport = GeminiMockTransport(sendHandler: { req in
            let n = callCount.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                try Data(#"{"type":"authorized_user","client_id":"c2","client_secret":"s2","refresh_token":"rt-2"}"#.utf8).write(to: adcURL)
                return HTTPResponseData(statusCode: 200, body: Data(#"{"access_token":"tok-stale","expires_in":3600}"#.utf8), url: req.url)
            }
            return HTTPResponseData(statusCode: 200, body: Data(#"{"access_token":"tok-fresh","expires_in":3600}"#.utf8), url: req.url)
        })
        let client = GoogleADCAuthClient(transport: transport, adcFileURLOverride: adcURL)
        do {
            _ = try await client.resolveAccessToken()
            XCTFail("Expected authRequired when ADC mutates mid-OAuth")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        let fresh = try await client.resolveAccessToken()
        XCTAssertEqual(fresh.accessToken, "tok-fresh")
        XCTAssertEqual(transport.recordedRequests.count, 2)

        // Removing the ADC file mid-OAuth must also fail closed without caching.
        let adcURL2 = dir.appendingPathComponent("adc2.json")
        try Data(#"{"type":"authorized_user","client_id":"c3","client_secret":"s3","refresh_token":"rt-3"}"#.utf8).write(to: adcURL2)
        let transport2 = GeminiMockTransport(sendHandler: { req in
            try FileManager.default.removeItem(at: adcURL2)
            return HTTPResponseData(statusCode: 200, body: Data(#"{"access_token":"tok-gone","expires_in":3600}"#.utf8), url: req.url)
        })
        let client2 = GoogleADCAuthClient(transport: transport2, adcFileURLOverride: adcURL2)
        do {
            _ = try await client2.resolveAccessToken()
            XCTFail("Expected authRequired when ADC removed mid-OAuth")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        do {
            _ = try await client2.resolveAccessToken()
            XCTFail("Expected authRequired after ADC removal")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        XCTAssertEqual(transport2.recordedRequests.count, 1)
    }

    func testRound3_ConcurrentTurnsSerializeSingleFlightAndSupersede() async throws {
        let validJSON = #"{"mode":"done","replyText":"gem-c-ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: validJSON, options: .fragmentsAllowed), encoding: .utf8)!
        let turnAStarted = expectation(description: "Gemini turn A started")
        let releaseGate = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))
        let inFlight = OSAllocatedUnfairLock<Int>(initialState: 0)
        let maxInFlight = OSAllocatedUnfairLock<Int>(initialState: 0)
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backend = GeminiVertexBackend(
            configuration: makeEndpoint(),
            authMode: .aiStudioAPIKey,
            transport: GeminiMockTransport(streamHandler: { req in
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
                return Self.makeSSEStream(lines: [
                    "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n"
                ], url: req.url)
            }),
            apiKeyProvider: { "k" }
        )
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        @Sendable func runTurn() async throws -> [DecisionStreamEvent] {
            var events: [DecisionStreamEvent] = []
            for try await event in backend.decide(request: req, abortToken: .never) { events.append(event) }
            return events
        }
        let waitB = expectation(description: "Gemini turn B waiting on turn A")
        let waitC = expectation(description: "Gemini turn C waiting on turn A")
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
        XCTAssertEqual(d.replyText, "gem-c-ok")
        XCTAssertEqual(maxInFlight.withLock { $0 }, 1)
        XCTAssertEqual(callIndex.withLock { $0 }, 2)
        await backend.cancelActiveTurn()
    }

    func testRound4_CancelActiveTurnDoesNotCancelNewerTurn() async throws {
        let validJSON = #"{"mode":"done","replyText":"gem-d-ok","annotations":null,"action":null}"#
        let esc = try String(data: JSONSerialization.data(withJSONObject: validJSON, options: .fragmentsAllowed), encoding: .utf8)!
        let turnAStarted = expectation(description: "Gemini turn A started")
        let turnACancelled = expectation(description: "Gemini cancelActiveTurn cancelled turn A")
        let turnDWaiting = expectation(description: "Gemini turn D waiting on turn A")
        let releaseA = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backend = GeminiVertexBackend(
            configuration: makeEndpoint(),
            authMode: .aiStudioAPIKey,
            transport: GeminiMockTransport(streamHandler: { req in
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
                return Self.makeSSEStream(lines: [
                    "data: {\"candidates\":[{\"index\":0,\"content\":{\"parts\":[{\"text\":\(esc)}]},\"finishReason\":\"STOP\"}]}\n\n"
                ], url: req.url)
            }),
            apiKeyProvider: { "k" }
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
        XCTAssertEqual(d.replyText, "gem-d-ok")
    }

    // MARK: - Test ASN.1 Helpers

    private func derLength(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        if count <= 0xFF { return [0x81, UInt8(count)] }
        return [0x82, UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)]
    }

    private func derNode(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + derLength(content.count) + content
    }

    private func wrapPKCS1InPKCS8(_ pkcs1: Data) -> Data {
        let version: [UInt8] = [0x02, 0x01, 0x00]
        let rsaAlgID = derNode(0x30, [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        let octet = derNode(0x04, [UInt8](pkcs1))
        return Data(derNode(0x30, version + rsaAlgID + octet))
    }

    private static func base64URLDecode(_ input: String) -> Data {
        var b64 = input.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: b64) ?? Data()
    }
}
