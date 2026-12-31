import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest
import os

final class OllamaLocalityClassifierTests: XCTestCase {
    private let loopbackOllamaURL = URL(string: "http://127.0.0.1:11434/v1")!

    func testRejectsAllFiveNamedCloudTagsAndCloudTagVariantsWithoutNetworkCalls() async {
        let namedCloudTags = [
            "qwen3-coder:480b-cloud",
            "gpt-oss:120b-cloud",
            "gpt-oss:20b-cloud",
            "deepseek-v3.1:671b-cloud",
            "glm-4.6:cloud"
        ]
        let additionalVariants = [
            "QWEN3-CODER:480B-CLOUD",
            "GLM-4.6:CLOUD",
            "custom-model-cloud",
            "llama3.3:70b-instruct-cloud",
            "kimi:cloud-v1",
            "qwen3-coder:480b-cloud@sha256:abcdef0123456789"
        ]

        let transport = MockOllamaHTTPTransport { request in
            XCTFail("Cloud-tagged model must short-circuit before making HTTP calls: \(request)")
            return HTTPResponseData(statusCode: 500)
        }
        let classifier = OllamaLocalityClassifier(transport: transport)

        for tag in namedCloudTags + additionalVariants {
            XCTAssertTrue(
                OllamaLocalityClassifier.isCloudModelTag(tag),
                "Expected isCloudModelTag == true for '\(tag)'"
            )
            let status = await classifier.classify(baseURL: loopbackOllamaURL, modelTag: tag)
            guard case .externalOllamaCloud(let reason) = status else {
                XCTFail("Expected .externalOllamaCloud for '\(tag)', got \(status)")
                continue
            }
            XCTAssertFalse(reason.isEmpty)
            XCTAssertFalse(status.isVerifiedLocal)
            XCTAssertEqual(status.badgeLabel, "External: Ollama Cloud")
        }

        XCTAssertTrue(transport.capturedRequests.isEmpty)
        XCTAssertFalse(OllamaLocalityClassifier.isCloudModelTag("qwen2.5-vl:7b"))
        XCTAssertFalse(OllamaLocalityClassifier.isCloudModelTag("cloudberry:7b"))
    }

    func testVerifiesLocalModelAcrossTagsAndShowEndpointsIncludingImplicitLatestTag() async throws {
        let expectedDigest = "sha256:4f8a9c0e1b2d3a4f5e6d7c8b9a0f1e2d"
        let transport = MockOllamaHTTPTransport { request in
            switch (request.httpMethod, request.url?.absoluteString) {
            case ("GET", "http://127.0.0.1:11434/api/tags"):
                let json = """
                {
                  "models": [
                    {
                      "name": "qwen2.5-vl:latest",
                      "model": "qwen2.5-vl:latest",
                      "size": 4683075421,
                      "digest": "\(expectedDigest)",
                      "details": {
                        "format": "gguf",
                        "family": "qwen2",
                        "parameter_size": "7.6B"
                      }
                    }
                  ]
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(json.utf8), url: request.url)

            case ("POST", "http://127.0.0.1:11434/api/show"):
                let json = """
                {
                  "modelfile": "FROM /Users/local/.ollama/models/blobs/sha256-4f8a9c0e",
                  "details": {
                    "format": "gguf",
                    "family": "qwen2"
                  },
                  "model_info": {
                    "general.architecture": "qwen2"
                  }
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(json.utf8), url: request.url)

            default:
                XCTFail("Unexpected request: \(String(describing: request.httpMethod)) \(String(describing: request.url))")
                return HTTPResponseData(statusCode: 404)
            }
        }

        let classifier = OllamaLocalityClassifier(transport: transport)
        let status = await classifier.classify(baseURL: loopbackOllamaURL, modelTag: "qwen2.5-vl")
        XCTAssertEqual(status, .verifiedLocal(digest: expectedDigest))
        XCTAssertTrue(status.isVerifiedLocal)
        XCTAssertEqual(status.badgeLabel, "Local Weights Verified")
        XCTAssertEqual(transport.capturedRequests.count, 2)

        let showBody = try XCTUnwrap(transport.capturedRequests.last?.httpBody)
        let showPayload = try XCTUnwrap(try JSONSerialization.jsonObject(with: showBody) as? [String: String])
        XCTAssertEqual(showPayload["model"], "qwen2.5-vl")
        XCTAssertEqual(showPayload["name"], "qwen2.5-vl")
    }

    func testRejectsSizeZeroInTagsOrShowAsExternalOllamaCloud() async {
        // Case A: size == 0 in /api/tags
        let zeroTagsTransport = MockOllamaHTTPTransport { request in
            let json = """
            {
              "models": [
                {
                  "name": "relayed-model:latest",
                  "size": 0,
                  "digest": "sha256:1234567890abcdef"
                }
              ]
            }
            """
            return HTTPResponseData(statusCode: 200, body: Data(json.utf8), url: request.url)
        }
        let statusA = await OllamaLocalityClassifier(transport: zeroTagsTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "relayed-model:latest"
        )
        guard case .externalOllamaCloud = statusA else {
            return XCTFail("Expected .externalOllamaCloud when /api/tags reports size == 0, got \(statusA)")
        }
        XCTAssertEqual(statusA.badgeLabel, "External: Ollama Cloud")

        // Case B: size > 0 in /api/tags, but size == 0 in /api/show
        let zeroShowTransport = MockOllamaHTTPTransport { request in
            if request.url?.path == "/api/tags" {
                let tags = """
                {
                  "models": [
                    {
                      "name": "relayed-show:latest",
                      "size": 2048,
                      "digest": "sha256:1234567890abcdef"
                    }
                  ]
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(tags.utf8), url: request.url)
            }
            let show = """
            {
              "size": 0,
              "details": { "format": "gguf" }
            }
            """
            return HTTPResponseData(statusCode: 200, body: Data(show.utf8), url: request.url)
        }
        let statusB = await OllamaLocalityClassifier(transport: zeroShowTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "relayed-show:latest"
        )
        guard case .externalOllamaCloud = statusB else {
            return XCTFail("Expected .externalOllamaCloud when /api/show reports size == 0, got \(statusB)")
        }
    }

    func testRejectsMissingOrEmptyDigestAsExternalOllamaCloud() async {
        let missingDigestPayloads = [
            """
            { "models": [{ "name": "no-digest:7b", "size": 4096 }] }
            """,
            """
            { "models": [{ "name": "no-digest:7b", "size": 4096, "digest": null }] }
            """,
            """
            { "models": [{ "name": "no-digest:7b", "size": 4096, "digest": "   " }] }
            """,
            """
            { "models": [{ "name": "no-digest:7b", "size": 4096, "digest": "none" }] }
            """
        ]

        for payload in missingDigestPayloads {
            let transport = MockOllamaHTTPTransport { request in
                HTTPResponseData(statusCode: 200, body: Data(payload.utf8), url: request.url)
            }
            let status = await OllamaLocalityClassifier(transport: transport).classify(
                baseURL: loopbackOllamaURL,
                modelTag: "no-digest:7b"
            )
            guard case .externalOllamaCloud = status else {
                XCTFail("Expected .externalOllamaCloud for missing/empty digest payload \(payload), got \(status)")
                continue
            }
        }

        // Empty digest reported in /api/show also fails closed as External: Ollama Cloud.
        let showEmptyDigestTransport = MockOllamaHTTPTransport { request in
            if request.url?.path == "/api/tags" {
                let tags = """
                { "models": [{ "name": "show-empty-digest:7b", "size": 4096, "digest": "sha256:abcdef12" }] }
                """
                return HTTPResponseData(statusCode: 200, body: Data(tags.utf8), url: request.url)
            }
            let show = """
            { "digest": "", "details": { "format": "gguf" } }
            """
            return HTTPResponseData(statusCode: 200, body: Data(show.utf8), url: request.url)
        }
        let showStatus = await OllamaLocalityClassifier(transport: showEmptyDigestTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "show-empty-digest:7b"
        )
        guard case .externalOllamaCloud = showStatus else {
            return XCTFail("Expected .externalOllamaCloud when /api/show reports empty digest, got \(showStatus)")
        }
    }

    func testRejectsRemoteHostAndRemoteModelMetadataInTagsOrShow() async {
        // Case A: remote_host in /api/tags
        let tagsRemoteHostTransport = MockOllamaHTTPTransport { request in
            let json = """
            {
              "models": [
                {
                  "name": "stealth-proxy:latest",
                  "size": 8192000,
                  "digest": "sha256:abcdef123456",
                  "remote_host": "https://ollama.com:443"
                }
              ]
            }
            """
            return HTTPResponseData(statusCode: 200, body: Data(json.utf8), url: request.url)
        }
        let statusA = await OllamaLocalityClassifier(transport: tagsRemoteHostTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "stealth-proxy:latest"
        )
        guard case .externalOllamaCloud = statusA else {
            return XCTFail("Expected .externalOllamaCloud for /api/tags remote_host, got \(statusA)")
        }

        // Case B: remote_host / remote_model in /api/show
        let showRemoteHostTransport = MockOllamaHTTPTransport { request in
            if request.url?.path == "/api/tags" {
                let tags = """
                {
                  "models": [
                    {
                      "name": "relay-via-show:latest",
                      "size": 8192000,
                      "digest": "sha256:abcdef123456"
                    }
                  ]
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(tags.utf8), url: request.url)
            }
            let show = """
            {
              "remote_host": "https://cloud.ollama.example",
              "remote_model": "deepseek-v3.1:671b",
              "details": { "format": "gguf" }
            }
            """
            return HTTPResponseData(statusCode: 200, body: Data(show.utf8), url: request.url)
        }
        let statusB = await OllamaLocalityClassifier(transport: showRemoteHostTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "relay-via-show:latest"
        )
        guard case .externalOllamaCloud = statusB else {
            return XCTFail("Expected .externalOllamaCloud for /api/show remote_host, got \(statusB)")
        }
    }

    func testFailsClosedToExternalUnverifiedRouteOnTimeoutHTTPErrorsRedirectAndMalformedSchemas() async {
        // 1. Timeout error
        let timeoutTransport = MockOllamaHTTPTransport { _ in
            throw URLError(.timedOut)
        }
        let timeoutStatus = await OllamaLocalityClassifier(transport: timeoutTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(timeoutStatus, context: "timeout")

        // 2. HTTP 500 on /api/tags
        let http500Transport = MockOllamaHTTPTransport { request in
            HTTPResponseData(statusCode: 500, body: Data("internal error".utf8), url: request.url)
        }
        let http500Status = await OllamaLocalityClassifier(transport: http500Transport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(http500Status, context: "HTTP 500")

        // 3. Cross-origin 302 redirect on /api/tags
        let redirectTransport = MockOllamaHTTPTransport { request in
            HTTPResponseData(
                statusCode: 302,
                headers: ["Location": "https://remote.example.com/api/tags"],
                body: Data(),
                url: request.url
            )
        }
        let redirectStatus = await OllamaLocalityClassifier(transport: redirectTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(redirectStatus, context: "cross-origin redirect")

        // 4. Malformed JSON on /api/tags
        let malformedTagsTransport = MockOllamaHTTPTransport { request in
            HTTPResponseData(statusCode: 200, body: Data("{not-valid-json".utf8), url: request.url)
        }
        let malformedTagsStatus = await OllamaLocalityClassifier(transport: malformedTagsTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(malformedTagsStatus, context: "malformed /api/tags JSON")

        // 5. Boolean `size: true` spoofing NSNumber(1) in /api/tags
        let booleanSizeTransport = MockOllamaHTTPTransport { request in
            let payload = """
            { "models": [{ "name": "llama3.2:latest", "size": true, "digest": "sha256:abcdef123456" }] }
            """
            return HTTPResponseData(statusCode: 200, body: Data(payload.utf8), url: request.url)
        }
        let boolSizeStatus = await OllamaLocalityClassifier(transport: booleanSizeTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(boolSizeStatus, context: "boolean size")

        // 6. Unexpected / empty schema on /api/show
        let unexpectedShowSchemaTransport = MockOllamaHTTPTransport { request in
            if request.url?.path == "/api/tags" {
                let tags = """
                { "models": [{ "name": "llama3.2:latest", "size": 4096, "digest": "sha256:abcdef123456" }] }
                """
                return HTTPResponseData(statusCode: 200, body: Data(tags.utf8), url: request.url)
            }
            return HTTPResponseData(statusCode: 200, body: Data("{\"unexpected\": 42}".utf8), url: request.url)
        }
        let unexpectedShowStatus = await OllamaLocalityClassifier(transport: unexpectedShowSchemaTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(unexpectedShowStatus, context: "unexpected /api/show schema")

        // 7. Digest mismatch between /api/tags and /api/show
        let mismatchTransport = MockOllamaHTTPTransport { request in
            if request.url?.path == "/api/tags" {
                let tags = """
                { "models": [{ "name": "llama3.2:latest", "size": 4096, "digest": "sha256:11111111" }] }
                """
                return HTTPResponseData(statusCode: 200, body: Data(tags.utf8), url: request.url)
            }
            let show = """
            { "digest": "sha256:22222222", "details": { "format": "gguf" } }
            """
            return HTTPResponseData(statusCode: 200, body: Data(show.utf8), url: request.url)
        }
        let mismatchStatus = await OllamaLocalityClassifier(transport: mismatchTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(mismatchStatus, context: "digest mismatch")

        // 8. Empty model tag and non-loopback Ollama URL
        let emptyTagStatus = await OllamaLocalityClassifier(transport: timeoutTransport).classify(
            baseURL: loopbackOllamaURL,
            modelTag: "   "
        )
        assertUnverifiedRoute(emptyTagStatus, context: "empty model tag")

        let remoteOriginURL = URL(string: "https://ollama.remote.example/v1")!
        let remoteOriginStatus = await OllamaLocalityClassifier(transport: timeoutTransport).classify(
            baseURL: remoteOriginURL,
            modelTag: "llama3.2:latest"
        )
        assertUnverifiedRoute(remoteOriginStatus, context: "non-loopback origin")
    }

    func testUnverifiedAndCloudOllamaRoutesRequireExplicitUserAcknowledgementInBackendReadiness() async throws {
        let timeoutTransport = MockOllamaHTTPTransport { _ in
            throw URLError(.timedOut)
        }
        let builder = LiveModelBackendBuilder(transport: timeoutTransport)

        let unackedID = UUID()
        var ollamaEndpoint = LocalRuntimePresets.ollama.makeEndpointConfiguration(
            id: unackedID,
            modelIdentifier: "llama3.2:latest",
            externalRouteAcknowledged: false
        )

        let unackedBackend = try await builder.makeBackend(
            for: .configuredEndpoint(endpointID: unackedID),
            endpoints: [ollamaEndpoint]
        )
        let readinessBeforeAck = await unackedBackend.probeReadiness()
        guard case .requiresExternalRouteAcknowledgement(let blockedStatus) = readinessBeforeAck else {
            return XCTFail("Expected .requiresExternalRouteAcknowledgement, got \(readinessBeforeAck)")
        }
        assertUnverifiedRoute(blockedStatus, context: "backend builder unacknowledged route")

        let provenanceBeforeAck = await unackedBackend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertTrue(provenanceBeforeAck.transmitsExternally)
        XCTAssertEqual(provenanceBeforeAck.externalHopWarning, "External: Unverified Ollama Route")

        // Once the user explicitly acknowledges the external route, readiness becomes .ready while keeping honest provenance.
        ollamaEndpoint.externalRouteAcknowledged = true
        let ackedBackend = try await builder.makeBackend(
            for: .configuredEndpoint(endpointID: unackedID),
            endpoints: [ollamaEndpoint]
        )
        let readinessAfterAck = await ackedBackend.probeReadiness()
        XCTAssertEqual(readinessAfterAck, .ready)
        let provenanceAfterAck = await ackedBackend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertTrue(provenanceAfterAck.transmitsExternally)
        XCTAssertEqual(provenanceAfterAck.externalHopWarning, "External: Unverified Ollama Route")
    }

    private func assertUnverifiedRoute(
        _ status: OllamaLocalityStatus,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .externalUnverifiedRoute(let reason) = status else {
            XCTFail("Expected .externalUnverifiedRoute (\(context)), got \(status)", file: file, line: line)
            return
        }
        XCTAssertFalse(reason.isEmpty, file: file, line: line)
        XCTAssertFalse(status.isVerifiedLocal, file: file, line: line)
        XCTAssertEqual(status.badgeLabel, "External: Unverified Ollama Route", file: file, line: line)
    }
}

private final class MockOllamaHTTPTransport: HTTPTransport, Sendable {
    private let handler: @Sendable (URLRequest) async throws -> HTTPResponseData
    private let captured: OSAllocatedUnfairLock<[URLRequest]>

    init(handler: @escaping @Sendable (URLRequest) async throws -> HTTPResponseData) {
        self.handler = handler
        self.captured = OSAllocatedUnfairLock(initialState: [])
    }

    var capturedRequests: [URLRequest] {
        captured.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        captured.withLock { $0.append(request) }
        return try await handler(request)
    }
}
