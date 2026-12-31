import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest
import os

final class OriginPinnedHTTPClientTests: XCTestCase {
    func testRefusesAllCrossOrigin3xxRedirectsWithoutForwardingCredentials() async throws {
        let redirectCodes = [300, 301, 302, 303, 307, 308, 399]
        let crossOriginTargets = [
            "https://evil.example.com/v1/chat/completions",
            "http://api.example.com/v1/chat/completions", // scheme downgrade https -> http
            "https://api.example.com:8443/v1/chat/completions", // port change 443 -> 8443
            "http://localhost:11434/v1/chat/completions" // host change
        ]

        let endpointURL = try XCTUnwrap(URL(string: "https://api.example.com/v1/chat/completions"))
        let pinnedOrigin = try XCTUnwrap(CanonicalOrigin(url: endpointURL))

        for code in redirectCodes {
            for location in crossOriginTargets {
                let transport = ScriptedHTTPTransport(responses: [
                    HTTPResponseData(
                        statusCode: code,
                        headers: ["Location": location],
                        url: endpointURL
                    )
                ])
                let client = OriginPinnedHTTPClient(
                    pinnedOrigin: pinnedOrigin,
                    transport: transport,
                    sleep: { _ in }
                )

                var req = URLRequest(url: endpointURL)
                req.httpMethod = "POST"
                req.httpBody = Data("{}".utf8)

                do {
                    _ = try await client.send(req, bearerToken: "sk-super-secret-token")
                    XCTFail("Expected cross-origin \(code) redirect to \(location) to be refused")
                } catch let error as ProviderError {
                    guard case .crossOriginRedirectRefused(let fromOrigin, _, let statusCode) = error else {
                        XCTFail("Unexpected ProviderError \(error) for status \(code)")
                        continue
                    }
                    XCTAssertEqual(fromOrigin, "https://api.example.com:443")
                    XCTAssertEqual(statusCode, code)
                    XCTAssertEqual(error.pauseReason, .networkError)
                }

                // Strictly 1 request sent (never followed the cross-origin redirect).
                XCTAssertEqual(transport.capturedRequests.count, 1)
            }
        }
    }

    func testURLSessionTaskDelegateBlocksCrossOrigin301_302_303_307_308() throws {
        let pinnedURL = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        let pinnedOrigin = try XCTUnwrap(CanonicalOrigin(url: pinnedURL))
        let evilURL = try XCTUnwrap(URL(string: "http://localhost:11434/v1/chat/completions"))

        let sessionConfig = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        for statusCode in [301, 302, 303, 307, 308] {
            let delegate = OriginPinnedSessionDelegate(defaultPinnedOrigin: pinnedOrigin)
            var initialReq = URLRequest(url: pinnedURL)
            initialReq.setValue("Bearer sk-local", forHTTPHeaderField: "Authorization")
            let dummyTask = session.dataTask(with: initialReq)

            let httpResponse = try XCTUnwrap(
                HTTPURLResponse(
                    url: pinnedURL,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": evilURL.absoluteString]
                )
            )
            var proposedReq = URLRequest(url: evilURL)
            proposedReq.setValue("Bearer sk-local", forHTTPHeaderField: "Authorization")

            struct RedirectCallbackOutcome: Sendable {
                var wasInvoked = false
                var forwardedRequest: URLRequest?
            }

            let forwardedBox = OSAllocatedUnfairLock(initialState: RedirectCallbackOutcome())
            delegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: httpResponse,
                newRequest: proposedReq
            ) { allowedRequest in
                forwardedBox.withLock { state in
                    state.wasInvoked = true
                    state.forwardedRequest = allowedRequest
                }
            }

            let decision = forwardedBox.withLock { $0 }
            XCTAssertTrue(decision.wasInvoked)
            XCTAssertNil(
                decision.forwardedRequest,
                "Delegate must pass nil to completionHandler for cross-origin \(statusCode)"
            )

            let recordedError = delegate.takeRefusedRedirectError(forTaskIdentifier: dummyTask.taskIdentifier)
            XCTAssertEqual(
                recordedError,
                .crossOriginRedirectRefused(
                    fromOrigin: "http://127.0.0.1:11434",
                    toOrigin: "http://localhost:11434",
                    statusCode: statusCode
                )
            )
            dummyTask.cancel()
        }
    }

    func testMaps401And403ToAuthRequiredWithoutRetry() async throws {
        let url = try XCTUnwrap(URL(string: "https://api.example.com/v1/responses"))
        for code in [401, 403] {
            let transport = ScriptedHTTPTransport(responses: [
                HTTPResponseData(statusCode: code, body: Data("Unauthorized".utf8), url: url)
            ])
            let client = try OriginPinnedHTTPClient(originURL: url, transport: transport, sleep: { _ in })

            do {
                _ = try await client.send(URLRequest(url: url), bearerToken: "sk-expired")
                XCTFail("Expected \(code) to throw .authRequired")
            } catch let error as ProviderError {
                XCTAssertEqual(error, .authRequired)
                XCTAssertEqual(error.pauseReason, .authRequired)
            }
            XCTAssertEqual(transport.capturedRequests.count, 1)
        }
    }

    func test429RetriesAtMostOnceWhenRetryAfterIsAtMostTwoSeconds() async throws {
        let url = try XCTUnwrap(URL(string: "https://api.example.com/v1/responses"))

        // Case 1: Retry-After = 1.5s -> 1 automatic retry -> 200 OK.
        let sleeps1 = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let transport1 = ScriptedHTTPTransport(responses: [
            HTTPResponseData(statusCode: 429, headers: ["retry-after": "1.5"], url: url),
            HTTPResponseData(statusCode: 200, body: Data("{\"ok\":true}".utf8), url: url)
        ])
        let client1 = try OriginPinnedHTTPClient(
            originURL: url,
            transport: transport1,
            sleep: { delay in sleeps1.withLock { $0.append(delay) } }
        )

        let okResponse = try await client1.send(URLRequest(url: url), bearerToken: "sk-test")
        XCTAssertEqual(okResponse.statusCode, 200)
        XCTAssertEqual(transport1.capturedRequests.count, 2)
        XCTAssertEqual(sleeps1.withLock { $0 }, [1.5])

        // Case 2: Retry-After = 2.0s followed by second 429 -> stops after 1 retry and throws quotaOrRateLimited.
        let sleeps2 = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let transport2 = ScriptedHTTPTransport(responses: [
            HTTPResponseData(statusCode: 429, headers: ["Retry-After": "2.0"], url: url),
            HTTPResponseData(statusCode: 429, headers: ["Retry-After": "1.0"], url: url),
            HTTPResponseData(statusCode: 200, url: url)
        ])
        let client2 = try OriginPinnedHTTPClient(
            originURL: url,
            transport: transport2,
            sleep: { delay in sleeps2.withLock { $0.append(delay) } }
        )

        do {
            _ = try await client2.send(URLRequest(url: url))
            XCTFail("Expected second 429 to fail without a second retry")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: 1.0))
        }
        XCTAssertEqual(transport2.capturedRequests.count, 2)
        XCTAssertEqual(sleeps2.withLock { $0 }, [2.0])

        // Case 3: Retry-After = 2.5s (> 2.0s) -> 0 retries, immediate quotaOrRateLimited.
        let sleeps3 = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let transport3 = ScriptedHTTPTransport(responses: [
            HTTPResponseData(statusCode: 429, headers: ["Retry-After": "2.5"], url: url),
            HTTPResponseData(statusCode: 200, url: url)
        ])
        let client3 = try OriginPinnedHTTPClient(
            originURL: url,
            transport: transport3,
            sleep: { delay in sleeps3.withLock { $0.append(delay) } }
        )

        do {
            _ = try await client3.send(URLRequest(url: url))
            XCTFail("Expected Retry-After > 2.0s to fail immediately")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: 2.5))
        }
        XCTAssertEqual(transport3.capturedRequests.count, 1)
        XCTAssertTrue(sleeps3.withLock { $0 }.isEmpty)
    }

    func testRedactsSecretCredentialsFromHTTPErrorsAndStreamsCleanly() async throws {
        let url = try XCTUnwrap(URL(string: "https://api.example.com/v1/chat/completions"))
        let secret = "sk-live-secret-998877"
        let leakedBody = Data("Upstream proxy rejected Bearer \(secret) for key \(secret)".utf8)

        let transport = ScriptedHTTPTransport(responses: [
            HTTPResponseData(statusCode: 502, body: leakedBody, url: url)
        ])
        let client = try OriginPinnedHTTPClient(originURL: url, transport: transport, sleep: { _ in })

        do {
            _ = try await client.send(URLRequest(url: url), bearerToken: secret)
            XCTFail("Expected 502 networkError")
        } catch let error as ProviderError {
            guard case .networkError(let msg) = error else {
                return XCTFail("Expected .networkError, got \(error)")
            }
            XCTAssertFalse(msg.contains(secret), "Leaked secret in error message: \(msg)")
            XCTAssertTrue(msg.contains("[REDACTED]"))
        }

        // Verify streaming chunks and mid-stream abort cancellation.
        let epochSource = AbortEpochSource()
        let abortToken = epochSource.issueToken()
        let streamingTransport = GatedStreamingTransport()
        let streamClient = try OriginPinnedHTTPClient(originURL: url, transport: streamingTransport, sleep: { _ in })

        let streamResp = try await streamClient.stream(
            URLRequest(url: url),
            bearerToken: secret,
            abortToken: abortToken
        )

        var iterator = streamResp.chunks.makeAsyncIterator()
        let firstChunk = try await iterator.next()
        XCTAssertEqual(firstChunk, Data("chunk-1\n".utf8))

        epochSource.bumpEpoch()
        do {
            _ = try await iterator.next()
            XCTFail("Expected stream iteration after abort to throw ProviderError.cancelled")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testR38A2MissingLocationFailsEvenWithProposedURLAndTaskCompletionClearsRefusedState() throws {
        let pinnedURL = try XCTUnwrap(URL(string: "https://api.example.com/v1/chat/completions"))
        let sameOriginTargetURL = try XCTUnwrap(URL(string: "https://api.example.com/v2/chat/completions"))
        let crossOriginTargetURL = try XCTUnwrap(URL(string: "https://evil.example.com/v1/chat/completions"))
        let pinnedOrigin = try XCTUnwrap(CanonicalOrigin(url: pinnedURL))
        let currentReq = URLRequest(url: pinnedURL)
        let sameOriginProposedReq = URLRequest(url: sameOriginTargetURL)
        let crossOriginProposedReq = URLRequest(url: crossOriginTargetURL)

        // (a) Missing/empty/whitespace Location header must return .missingOrInvalidLocation even when proposedRequest has a same-origin URL.
        for badLocation in [nil, "", "   "] as [String?] {
            let decision = OriginRedirectPolicy.evaluateRedirect(
                pinnedOrigin: pinnedOrigin,
                currentRequest: currentReq,
                statusCode: 302,
                responseURL: pinnedURL,
                locationHeader: badLocation,
                proposedRequest: sameOriginProposedReq
            )
            guard case .missingOrInvalidLocation = decision else {
                XCTFail("Expected .missingOrInvalidLocation for Location=\(String(describing: badLocation)), got \(decision)")
                continue
            }
        }

        // Valid same-origin Location header with cross-origin proposedRequest must still be refused.
        let disagreeingDecision = OriginRedirectPolicy.evaluateRedirect(
            pinnedOrigin: pinnedOrigin,
            currentRequest: currentReq,
            statusCode: 302,
            responseURL: pinnedURL,
            locationHeader: sameOriginTargetURL.absoluteString,
            proposedRequest: crossOriginProposedReq
        )
        guard case .refuseCrossOrigin(let disagreeError) = disagreeingDecision else {
            return XCTFail("Expected .refuseCrossOrigin when proposedRequest origin disagrees, got \(disagreeingDecision)")
        }
        XCTAssertEqual(
            disagreeError,
            .crossOriginRedirectRefused(
                fromOrigin: "https://api.example.com:443",
                toOrigin: "https://evil.example.com:443",
                statusCode: 302
            )
        )

        // (b) didCompleteWithError clears recorded refusedError state for both nil error and cancellation error.
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let delegate = OriginPinnedSessionDelegate(defaultPinnedOrigin: pinnedOrigin)

        let task1 = session.dataTask(with: currentReq)
        defer { task1.cancel() }
        let crossOriginResponse = try XCTUnwrap(
            HTTPURLResponse(
                url: pinnedURL,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": crossOriginTargetURL.absoluteString]
            )
        )
        let allowed1Box = OSAllocatedUnfairLock<URLRequest?>(initialState: crossOriginProposedReq)
        delegate.urlSession(
            session,
            task: task1,
            willPerformHTTPRedirection: crossOriginResponse,
            newRequest: crossOriginProposedReq
        ) { req in
            allowed1Box.withLock { $0 = req }
        }
        XCTAssertNil(allowed1Box.withLock { $0 })
        delegate.urlSession(session, task: task1, didCompleteWithError: nil)
        XCTAssertNil(delegate.takeRefusedRedirectError(forTaskIdentifier: task1.taskIdentifier))

        let task2 = session.dataTask(with: currentReq)
        defer { task2.cancel() }
        let missingLocationResponse = try XCTUnwrap(
            HTTPURLResponse(
                url: pinnedURL,
                statusCode: 307,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )
        )
        let allowed2Box = OSAllocatedUnfairLock<URLRequest?>(initialState: sameOriginProposedReq)
        delegate.urlSession(
            session,
            task: task2,
            willPerformHTTPRedirection: missingLocationResponse,
            newRequest: sameOriginProposedReq
        ) { req in
            allowed2Box.withLock { $0 = req }
        }
        XCTAssertNil(allowed2Box.withLock { $0 })
        delegate.urlSession(session, task: task2, didCompleteWithError: URLError(.cancelled))
        XCTAssertNil(delegate.takeRefusedRedirectError(forTaskIdentifier: task2.taskIdentifier))
    }
}

// MARK: - Offline Transport Test Doubles

private final class ScriptedHTTPTransport: HTTPTransport, Sendable {
    private struct State: Sendable {
        var queued: [HTTPResponseData]
        var requests: [URLRequest] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(responses: [HTTPResponseData]) {
        self.state = OSAllocatedUnfairLock(initialState: State(queued: responses))
    }

    var capturedRequests: [URLRequest] {
        state.withLock { $0.requests }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        state.withLock { s in
            s.requests.append(request)
            if s.queued.isEmpty {
                return HTTPResponseData(statusCode: 500)
            }
            return s.queued.removeFirst()
        }
    }
}

private final class GatedStreamingTransport: HTTPTransport, Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        HTTPResponseData(statusCode: 200)
    }

    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data("chunk-1\n".utf8))
            // Holds open until cancelled by AbortToken.
        }
        return HTTPByteStreamResponse(statusCode: 200, url: request.url, chunks: chunks)
    }
}
