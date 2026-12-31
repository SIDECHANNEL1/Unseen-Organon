import Foundation
import os
import SkydiveCore
@testable import SkydiveProviders
import Synchronization
import XCTest

private final class TypedDecisionMockTransport: HTTPTransport, Sendable {
    private let handler: @Sendable (URLRequest) async throws -> HTTPResponseData
    private let recorded = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

    init(_ handler: @escaping @Sendable (URLRequest) async throws -> HTTPResponseData) {
        self.handler = handler
    }

    var recordedRequests: [URLRequest] { recorded.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        recorded.withLock { $0.append(request) }
        return try await handler(request)
    }
}

final class TypedDecisionBackendsTests: XCTestCase {
    private func makeSampleRequest() -> TypedDecisionRequest {
        TypedDecisionRequest(
            snapshotEpoch: 7,
            state: "app: Notes\ncandidates:\n- opt-1: AXButton: Save",
            questions: [
                .choice(
                    id: "next-step",
                    instructions: "Save the document",
                    options: [
                        DecisionOption(
                            id: "opt-1",
                            description: "AXButton: Save",
                            action: ActionSpec(target: .candidateID("#e1"), kind: .click, expectedDelta: "secret-coord-action")
                        ),
                        DecisionOption(id: "opt-abstain", description: "Abstain", isAbstain: true)
                    ]
                )
            ]
        )
    }

    func testCodecStripsPrebuiltActionsAndFailsClosedOnMalformedResponses() throws {
        let req = makeSampleRequest()
        let encoded = try TypedDecisionHTTPCodec.encodeRequestBody(req, modelID: "local-d1")
        let encodedString = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(encodedString.contains("secret-coord-action"))
        XCTAssertFalse(encodedString.contains("#e1"))
        XCTAssertFalse(encodedString.contains("\"action\""))
        XCTAssertFalse(encodedString.contains("\"click\""))

        let reqID = req.requestID.uuidString.lowercased()
        let valid = """
        {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":0.92,"probabilities":{"opt-1":0.92,"opt-abstain":0.08},"abstained":false}
        """
        let okResult = try TypedDecisionHTTPCodec.decodeResponse(data: Data(valid.utf8), expectedRequest: req)
        XCTAssertEqual(okResult.chosenOptionID, "opt-1")
        XCTAssertEqual(okResult.confidence, 0.92)
        XCTAssertFalse(okResult.abstained)

        // Unknown option ID fails closed to abstain.
        let unknown = """
        {"request_id":"\(reqID)","chosen_option_id":"opt-evil","confidence":0.99,"abstained":false}
        """
        let unknownRes = try TypedDecisionHTTPCodec.decodeResponse(data: Data(unknown.utf8), expectedRequest: req)
        XCTAssertTrue(unknownRes.abstained)
        XCTAssertNil(unknownRes.chosenOptionID)

        // Out-of-range probability, boolean-as-number confidence, string abstained, and array probabilities fail closed to abstain.
        for bad in [
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","probabilities":{"opt-1":1.5},"abstained":false}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":true,"abstained":false}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":-0.1,"abstained":false}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":0.99,"abstained":"true"}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":0.99,"probabilities":[]}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":0.99,"abstained":null}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":0.99,"probabilities":null}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","confidence":null,"abstained":false}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":123,"confidence":0.99,"abstained":false}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","chosenOptionID":123,"confidence":0.99}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":123,"chosenOptionID":"opt-1","confidence":0.99}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","chosenOptionID":"opt-2","confidence":0.99}
            """,
            """
            {"request_id":"\(reqID)","chosen_option_id":"opt-1","chosenOptionID":null,"confidence":0.99}
            """
        ] {
            let parsed = try TypedDecisionHTTPCodec.decodeResponse(data: Data(bad.utf8), expectedRequest: req)
            XCTAssertTrue(parsed.abstained)
            XCTAssertNil(parsed.chosenOptionID)
        }

        // Missing, non-string, and mismatched request_id throw invalidStructuredOutput.
        for badReqID in [
            """
            {"chosen_option_id":"opt-1","confidence":0.9}
            """,
            """
            {"request_id":123,"chosen_option_id":"opt-1","confidence":0.9}
            """,
            """
            {"request_id":"00000000-0000-0000-0000-000000000000","chosen_option_id":"opt-1","confidence":0.9}
            """
        ] {
            XCTAssertThrowsError(try TypedDecisionHTTPCodec.decodeResponse(data: Data(badReqID.utf8), expectedRequest: req))
        }
    }

    func testLocalLoopbackBackendEnforcesLoopbackOnlyAndZeroExternalEgress() async throws {
        let req = makeSampleRequest()
        let reqID = req.requestID.uuidString.lowercased()
        let okBody = Data("{\"request_id\":\"\(reqID)\",\"chosen_option_id\":\"opt-1\",\"confidence\":0.9}".utf8)
        let transport = TypedDecisionMockTransport { r in
            HTTPResponseData(statusCode: 200, body: okBody, url: r.url)
        }
        let localConfig = EndpointConfiguration(displayName: "Local d1", preset: .openAICompatibleCustom, baseURLString: "http://127.0.0.1:8090", modelIdentifier: "d1-3b")
        let localBackend = LocalLoopbackDecisionBackend(configuration: localConfig, transport: transport)
        let caps = await localBackend.capabilities()
        XCTAssertTrue(caps.isLocalWeights)
        XCTAssertEqual(caps.maxImagesPerRequest, 0)

        let res = try await localBackend.decideTyped(req, abortToken: .never)
        XCTAssertEqual(res.chosenOptionID, "opt-1")
        XCTAssertEqual(transport.recordedRequests.first?.url?.absoluteString, "http://127.0.0.1:8090/v1/decide")

        // Non-loopback host, userinfo, query, and redirects must be rejected.
        for badURL in [
            "https://api.example.com",
            "http://user:pass@127.0.0.1:8090",
            "http://127.0.0.1:8090?evil=1"
        ] {
            let badTransport = TypedDecisionMockTransport { r in HTTPResponseData(statusCode: 200, body: okBody, url: r.url) }
            let cfg = EndpointConfiguration(displayName: "Bad", preset: .openAICompatibleCustom, baseURLString: badURL, modelIdentifier: "d1-3b")
            let backend = LocalLoopbackDecisionBackend(configuration: cfg, transport: badTransport)
            do {
                _ = try await backend.decideTyped(req, abortToken: .never)
                XCTFail("Expected rejection for \(badURL)")
            } catch let error as ProviderError {
                guard case .networkError = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertTrue(badTransport.recordedRequests.isEmpty)
        }

        // Cross-origin redirect refused.
        let redirectTransport = TypedDecisionMockTransport { r in
            HTTPResponseData(statusCode: 302, headers: ["Location": "https://evil.example.net/steal"], body: Data(), url: r.url)
        }
        let redirectBackend = LocalLoopbackDecisionBackend(configuration: localConfig, transport: redirectTransport)
        do {
            _ = try await redirectBackend.decideTyped(req, abortToken: .never)
            XCTFail("Expected redirect refusal")
        } catch let error as ProviderError {
            guard case .crossOriginRedirectRefused = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testHostedJevAndCloudflareClefPinOriginRedactSecretsAndRequireAuth() async throws {
        let req = makeSampleRequest()
        let reqID = req.requestID.uuidString.lowercased()
        let okBody = Data("{\"request_id\":\"\(reqID)\",\"chosen_option_id\":\"opt-1\",\"confidence\":0.88}".utf8)

        let jevSecret = "jev-secret-token-xyz"
        let jevTransport = TypedDecisionMockTransport { r in
            XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer \(jevSecret)")
            return HTTPResponseData(statusCode: 500, body: Data("boom \(jevSecret)".utf8), url: r.url)
        }
        let jev = TypeSafeJevBackend(transport: jevTransport, apiKeyProvider: { jevSecret })
        let jevCaps = await jev.capabilities()
        XCTAssertFalse(jevCaps.isLocalWeights)
        XCTAssertEqual(jevCaps.maxImagesPerRequest, 0)
        do {
            _ = try await jev.decideTyped(req, abortToken: .never)
            XCTFail("Expected redacted error")
        } catch let error as ProviderError {
            guard case .networkError(let msg) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertFalse(msg.contains(jevSecret))
            XCTAssertTrue(msg.contains("[REDACTED]"))
        }

        // Missing key returns authRequired.
        let jevNoAuth = TypeSafeJevBackend(transport: jevTransport, apiKeyProvider: { nil })
        do {
            _ = try await jevNoAuth.decideTyped(req, abortToken: .never)
            XCTFail("Expected authRequired")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .authRequired)
        }

        // Cloudflare Clef validates hex accountID and pins api.cloudflare.com.
        let cfTransport = TypedDecisionMockTransport { r in HTTPResponseData(statusCode: 200, body: okBody, url: r.url) }
        let badCF = CloudflareClefBackend(accountID: "../evil", transport: cfTransport, apiTokenProvider: { "tok" })
        do {
            _ = try await badCF.decideTyped(req, abortToken: .never)
            XCTFail("Expected invalid accountID rejection")
        } catch let error as ProviderError {
            guard case .networkError = error else { return XCTFail("Unexpected: \(error)") }
        }
        XCTAssertTrue(cfTransport.recordedRequests.isEmpty)

        let goodCF = CloudflareClefBackend(accountID: "0123456789abcdef", transport: cfTransport, apiTokenProvider: { "tok" })
        let cfRes = try await goodCF.decideTyped(req, abortToken: .never)
        XCTAssertEqual(cfRes.chosenOptionID, "opt-1")
        XCTAssertTrue(cfTransport.recordedRequests.first?.url?.host == "api.cloudflare.com")

        // Credential-provider errors never leak secret text.
        enum SecretProviderError: Error { case boom(String) }
        let leakingJev = TypeSafeJevBackend(transport: jevTransport, apiKeyProvider: { throw SecretProviderError.boom("sk-leak-999") })
        do {
            _ = try await leakingJev.decideTyped(req, abortToken: .never)
            XCTFail("Expected authRequired")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }
        let leakingCF = CloudflareClefBackend(accountID: "0123456789abcdef", transport: cfTransport, apiTokenProvider: { throw SecretProviderError.boom("cf-leak-999") })
        do {
            _ = try await leakingCF.decideTyped(req, abortToken: .never)
            XCTFail("Expected authRequired")
        } catch let error as ProviderError { XCTAssertEqual(error, .authRequired) }

        // Pre-aborted token never sends HTTP.
        let abortTransport = TypedDecisionMockTransport { r in HTTPResponseData(statusCode: 200, body: okBody, url: r.url) }
        let abortJev = TypeSafeJevBackend(transport: abortTransport, apiKeyProvider: { "tok" })
        do {
            _ = try await abortJev.decideTyped(req, abortToken: .preAborted)
            XCTFail("Expected cancelled")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertTrue(abortTransport.recordedRequests.isEmpty)
    }
}
