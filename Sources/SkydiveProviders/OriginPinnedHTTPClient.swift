import Foundation
import SkydiveCore
import os

public struct HTTPResponseData: Sendable, Equatable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data
    public var url: URL?

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        body: Data = Data(),
        url: URL? = nil
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.url = url
    }

    public func headerValue(for name: String) -> String? {
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }
}

public struct HTTPByteStreamResponse: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var url: URL?
    public var chunks: AsyncThrowingStream<Data, Error>

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        url: URL? = nil,
        chunks: AsyncThrowingStream<Data, Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.url = url
        self.chunks = chunks
    }

    public func headerValue(for name: String) -> String? {
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponseData
    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse
}

public extension HTTPTransport {
    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        let response = try await send(request)
        let body = response.body
        return HTTPByteStreamResponse(
            statusCode: response.statusCode,
            headers: response.headers,
            url: response.url,
            chunks: AsyncThrowingStream { continuation in
                if !body.isEmpty {
                    continuation.yield(body)
                }
                continuation.finish()
            }
        )
    }
}

public enum OriginRedirectDecision: Sendable, Equatable {
    case allowSameOrigin(URLRequest)
    case refuseCrossOrigin(ProviderError)
    case missingOrInvalidLocation(ProviderError)
}

public enum OriginRedirectPolicy: Sendable {
    public static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "x-api-key",
        "x-goog-api-key",
        "proxy-authorization",
        "cookie"
    ]

    public static func evaluateRedirect(
        pinnedOrigin: CanonicalOrigin,
        currentRequest: URLRequest,
        statusCode: Int,
        responseURL: URL?,
        locationHeader: String?,
        proposedRequest: URLRequest? = nil
    ) -> OriginRedirectDecision {
        let resolvedTargetURL: URL?
        if let locationHeader {
            let trimmed = locationHeader.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                resolvedTargetURL = nil
            } else if let base = responseURL ?? currentRequest.url {
                resolvedTargetURL = URL(string: trimmed, relativeTo: base)?.absoluteURL
            } else {
                resolvedTargetURL = URL(string: trimmed)
            }
        } else {
            resolvedTargetURL = nil
        }

        guard let targetURL = resolvedTargetURL else {
            return .missingOrInvalidLocation(
                .networkError("HTTP \(statusCode) redirect missing valid Location header.")
            )
        }

        let targetOrigin = CanonicalOrigin(url: targetURL)
        guard let targetOrigin, targetOrigin == pinnedOrigin else {
            let targetLabel = targetOrigin?.originString ?? sanitizeURLWithoutSecrets(targetURL)
            return .refuseCrossOrigin(
                .crossOriginRedirectRefused(
                    fromOrigin: pinnedOrigin.originString,
                    toOrigin: targetLabel,
                    statusCode: statusCode
                )
            )
        }

        if let proposedURL = proposedRequest?.url {
            let proposedOrigin = CanonicalOrigin(url: proposedURL)
            guard let proposedOrigin, proposedOrigin == pinnedOrigin else {
                let proposedLabel = proposedOrigin?.originString ?? sanitizeURLWithoutSecrets(proposedURL)
                return .refuseCrossOrigin(
                    .crossOriginRedirectRefused(
                        fromOrigin: pinnedOrigin.originString,
                        toOrigin: proposedLabel,
                        statusCode: statusCode
                    )
                )
            }
        }

        var nextRequest = proposedRequest ?? currentRequest
        nextRequest.url = targetURL

        // RFC 9110: 303 converts non-GET/HEAD to GET without body; 301/302 convert POST to GET.
        let originalMethod = (currentRequest.httpMethod ?? "GET").uppercased()
        if statusCode == 303 && originalMethod != "GET" && originalMethod != "HEAD" {
            nextRequest.httpMethod = "GET"
            nextRequest.httpBody = nil
            nextRequest.setValue(nil, forHTTPHeaderField: "Content-Length")
            nextRequest.setValue(nil, forHTTPHeaderField: "Content-Type")
        } else if (statusCode == 301 || statusCode == 302) && originalMethod == "POST" {
            nextRequest.httpMethod = "GET"
            nextRequest.httpBody = nil
            nextRequest.setValue(nil, forHTTPHeaderField: "Content-Length")
            nextRequest.setValue(nil, forHTTPHeaderField: "Content-Type")
        }

        return .allowSameOrigin(nextRequest)
    }

    public static func stripSensitiveHeaders(from request: inout URLRequest) {
        guard let fields = request.allHTTPHeaderFields else {
            return
        }
        for key in fields.keys where sensitiveHeaderNames.contains(key.lowercased()) {
            request.setValue(nil, forHTTPHeaderField: key)
        }
    }

    fileprivate static func sanitizeURLWithoutSecrets(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return "invalid-redirect-target"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "\(components.scheme ?? "")://\(components.host ?? "")"
    }
}

/// `URLSessionTaskDelegate` enforcing strict origin pinning across all `3xx` (`300...399`) HTTP redirects.
public final class OriginPinnedSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private struct TaskPinState: Sendable {
        var pinnedOrigin: CanonicalOrigin?
        var refusedError: ProviderError?
    }

    private let defaultPinnedOrigin: CanonicalOrigin?
    private let autoFollowSameOriginRedirects: Bool
    private let taskStates: OSAllocatedUnfairLock<[Int: TaskPinState]>

    public init(
        defaultPinnedOrigin: CanonicalOrigin? = nil,
        autoFollowSameOriginRedirects: Bool = false
    ) {
        self.defaultPinnedOrigin = defaultPinnedOrigin
        self.autoFollowSameOriginRedirects = autoFollowSameOriginRedirects
        self.taskStates = OSAllocatedUnfairLock(initialState: [:])
        super.init()
    }

    public func pin(origin: CanonicalOrigin, forTaskIdentifier taskIdentifier: Int) {
        taskStates.withLock { table in
            table[taskIdentifier] = TaskPinState(pinnedOrigin: origin, refusedError: nil)
        }
    }

    public func takeRefusedRedirectError(forTaskIdentifier taskIdentifier: Int) -> ProviderError? {
        taskStates.withLock { table in
            let error = table[taskIdentifier]?.refusedError
            table.removeValue(forKey: taskIdentifier)
            return error
        }
    }

    public func clearTaskState(forTaskIdentifier taskIdentifier: Int) {
        taskStates.withLock { table in
            _ = table.removeValue(forKey: taskIdentifier)
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let taskID = task.taskIdentifier
        let currentRequest = task.originalRequest ?? task.currentRequest ?? request
        let resolvedPinnedOrigin = taskStates.withLock { table in
            table[taskID]?.pinnedOrigin
        } ?? defaultPinnedOrigin ?? currentRequest.url.flatMap(CanonicalOrigin.init(url:))

        guard let pinnedOrigin = resolvedPinnedOrigin else {
            let err = ProviderError.networkError("Cannot verify origin for HTTP redirect.")
            taskStates.withLock { table in
                table[taskID, default: TaskPinState()].refusedError = err
            }
            completionHandler(nil)
            return
        }

        guard (300...399).contains(response.statusCode) else {
            completionHandler(nil)
            return
        }

        let decision = OriginRedirectPolicy.evaluateRedirect(
            pinnedOrigin: pinnedOrigin,
            currentRequest: currentRequest,
            statusCode: response.statusCode,
            responseURL: response.url,
            locationHeader: response.value(forHTTPHeaderField: "Location"),
            proposedRequest: request
        )

        switch decision {
        case .allowSameOrigin(let nextRequest):
            if autoFollowSameOriginRedirects {
                completionHandler(nextRequest)
            } else {
                completionHandler(nil)
            }
        case .refuseCrossOrigin(let error), .missingOrInvalidLocation(let error):
            taskStates.withLock { table in
                var entry = table[taskID] ?? TaskPinState(pinnedOrigin: pinnedOrigin, refusedError: nil)
                entry.refusedError = error
                table[taskID] = entry
            }
            completionHandler(nil)
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        clearTaskState(forTaskIdentifier: task.taskIdentifier)
    }
}

public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
    private let session: URLSession
    private let delegate: OriginPinnedSessionDelegate

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        pinnedOrigin: CanonicalOrigin? = nil,
        autoFollowSameOriginRedirects: Bool = false
    ) {
        let copy = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        copy.httpShouldSetCookies = false
        copy.httpCookieAcceptPolicy = .never
        copy.urlCredentialStorage = nil
        copy.urlCache = nil

        let sessionDelegate = OriginPinnedSessionDelegate(
            defaultPinnedOrigin: pinnedOrigin,
            autoFollowSameOriginRedirects: autoFollowSameOriginRedirects
        )
        self.delegate = sessionDelegate
        self.session = URLSession(configuration: copy, delegate: sessionDelegate, delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let (data, urlResponse) = try await session.data(for: request)
        guard let http = urlResponse as? HTTPURLResponse else {
            throw ProviderError.networkError("Received non-HTTP response.")
        }
        return HTTPResponseData(
            statusCode: http.statusCode,
            headers: Self.normalizeHeaders(http.allHeaderFields),
            body: data,
            url: http.url
        )
    }

    public func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        let (asyncBytes, urlResponse) = try await session.bytes(for: request)
        guard let http = urlResponse as? HTTPURLResponse else {
            throw ProviderError.networkError("Received non-HTTP stream response.")
        }

        let headers = Self.normalizeHeaders(http.allHeaderFields)
        let statusCode = http.statusCode
        let responseURL = http.url

        // For non-2xx responses, collect the error payload up front (bounded to 16 KiB) for status handling.
        if !(200...299).contains(statusCode) {
            var errorBuffer = Data()
            var iterator = asyncBytes.makeAsyncIterator()
            while errorBuffer.count < 16_384, let byte = try await iterator.next() {
                errorBuffer.append(byte)
            }
            let captured = errorBuffer
            return HTTPByteStreamResponse(
                statusCode: statusCode,
                headers: headers,
                url: responseURL,
                chunks: AsyncThrowingStream { continuation in
                    if !captured.isEmpty {
                        continuation.yield(captured)
                    }
                    continuation.finish()
                }
            )
        }

        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let readerTask = Task {
                do {
                    var lineBuffer = Data()
                    lineBuffer.reserveCapacity(512)
                    for try await byte in asyncBytes {
                        try Task.checkCancellation()
                        lineBuffer.append(byte)
                        if byte == 0x0A || lineBuffer.count >= 4_096 {
                            continuation.yield(lineBuffer)
                            lineBuffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !lineBuffer.isEmpty {
                        continuation.yield(lineBuffer)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: ProviderError.cancelled)
                } catch let urlError as URLError where urlError.code == .cancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                readerTask.cancel()
            }
        }

        return HTTPByteStreamResponse(
            statusCode: statusCode,
            headers: headers,
            url: responseURL,
            chunks: stream
        )
    }

    private static func normalizeHeaders(_ rawHeaders: [AnyHashable: Any]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(rawHeaders.count)
        for (key, value) in rawHeaders {
            result[String(describing: key)] = String(describing: value)
        }
        return result
    }
}

public struct OriginPinnedHTTPClient: Sendable {
    public static let maxAutomaticRetryAfterSeconds: TimeInterval = 2.0
    public static let maxSameOriginRedirects: Int = 3

    public let pinnedOrigin: CanonicalOrigin
    private let transport: any HTTPTransport
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private let configuredRedactedSecrets: [String]

    public init(
        pinnedOrigin: CanonicalOrigin,
        transport: (any HTTPTransport)? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            if seconds > 0 {
                try await Task.sleep(for: .seconds(seconds))
            }
        },
        now: @escaping @Sendable () -> Date = { Date() },
        redactedSecrets: [String] = []
    ) {
        self.pinnedOrigin = pinnedOrigin
        self.transport = transport ?? URLSessionHTTPTransport(pinnedOrigin: pinnedOrigin)
        self.sleep = sleep
        self.now = now
        self.configuredRedactedSecrets = redactedSecrets.filter { !$0.isEmpty }
    }

    public init(
        originURL: URL,
        transport: (any HTTPTransport)? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            if seconds > 0 {
                try await Task.sleep(for: .seconds(seconds))
            }
        },
        now: @escaping @Sendable () -> Date = { Date() },
        redactedSecrets: [String] = []
    ) throws {
        guard let origin = CanonicalOrigin(url: originURL) else {
            throw ProviderError.networkError("Invalid endpoint origin URL.")
        }
        self.init(
            pinnedOrigin: origin,
            transport: transport,
            sleep: sleep,
            now: now,
            redactedSecrets: redactedSecrets
        )
    }

    public func send(
        _ request: URLRequest,
        bearerToken: String? = nil,
        additionalRedactedSecrets: [String] = [],
        passThroughClientErrors: Set<Int> = [],
        abortToken: AbortToken = .never
    ) async throws -> HTTPResponseData {
        let secrets = collectSecrets(bearerToken: bearerToken, extra: additionalRedactedSecrets)
        var preparedRequest = try preparePinnedRequest(request, bearerToken: bearerToken)

        var rateLimitRetries = 0
        var redirectHops = 0

        while true {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            let attemptRequest = preparedRequest
            let activeTransport = self.transport
            let response = try await performWithCancellation(
                abortToken: abortToken,
                secrets: secrets
            ) {
                try await activeTransport.send(attemptRequest)
            }

            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            if (200...299).contains(response.statusCode) {
                return response
            }

            if (300...399).contains(response.statusCode) {
                let decision = OriginRedirectPolicy.evaluateRedirect(
                    pinnedOrigin: pinnedOrigin,
                    currentRequest: preparedRequest,
                    statusCode: response.statusCode,
                    responseURL: response.url,
                    locationHeader: response.headerValue(for: "Location")
                )
                switch decision {
                case .refuseCrossOrigin(let error), .missingOrInvalidLocation(let error):
                    throw error
                case .allowSameOrigin(let redirectedRequest):
                    redirectHops += 1
                    guard redirectHops <= Self.maxSameOriginRedirects else {
                        throw ProviderError.networkError("Exceeded same-origin HTTP redirect limit.")
                    }
                    preparedRequest = try preparePinnedRequest(redirectedRequest, bearerToken: bearerToken)
                    continue
                }
            }

            if response.statusCode == 401 || response.statusCode == 403 {
                throw ProviderError.authRequired
            }

            if response.statusCode == 429 {
                let retryAfter = parseRetryAfterSeconds(response.headerValue(for: "Retry-After"))
                if rateLimitRetries == 0,
                   let retryAfter,
                   retryAfter >= 0,
                   retryAfter <= Self.maxAutomaticRetryAfterSeconds {
                    rateLimitRetries += 1
                    try await sleepWithAbort(seconds: retryAfter, abortToken: abortToken)
                    continue
                }
                throw ProviderError.quotaOrRateLimited(retryAfterSeconds: retryAfter)
            }

            if passThroughClientErrors.contains(response.statusCode) {
                return response
            }

            throw ProviderError.networkError(
                formatHTTPErrorMessage(statusCode: response.statusCode, body: response.body, secrets: secrets)
            )
        }
    }

    public func stream(
        _ request: URLRequest,
        bearerToken: String? = nil,
        additionalRedactedSecrets: [String] = [],
        passThroughClientErrors: Set<Int> = [],
        abortToken: AbortToken = .never
    ) async throws -> HTTPByteStreamResponse {
        let secrets = collectSecrets(bearerToken: bearerToken, extra: additionalRedactedSecrets)
        var preparedRequest = try preparePinnedRequest(request, bearerToken: bearerToken)

        var rateLimitRetries = 0
        var redirectHops = 0

        while true {
            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            let attemptRequest = preparedRequest
            let activeTransport = self.transport
            let response = try await performWithCancellation(
                abortToken: abortToken,
                secrets: secrets
            ) {
                try await activeTransport.stream(attemptRequest)
            }

            try abortToken.throwIfAborted()
            try Task.checkCancellation()

            if (200...299).contains(response.statusCode) {
                return wrapStreamWithAbortAndRedaction(
                    response: response,
                    abortToken: abortToken,
                    secrets: secrets
                )
            }

            if (300...399).contains(response.statusCode) {
                let decision = OriginRedirectPolicy.evaluateRedirect(
                    pinnedOrigin: pinnedOrigin,
                    currentRequest: preparedRequest,
                    statusCode: response.statusCode,
                    responseURL: response.url,
                    locationHeader: response.headerValue(for: "Location")
                )
                switch decision {
                case .refuseCrossOrigin(let error), .missingOrInvalidLocation(let error):
                    throw error
                case .allowSameOrigin(let redirectedRequest):
                    redirectHops += 1
                    guard redirectHops <= Self.maxSameOriginRedirects else {
                        throw ProviderError.networkError("Exceeded same-origin HTTP redirect limit.")
                    }
                    preparedRequest = try preparePinnedRequest(redirectedRequest, bearerToken: bearerToken)
                    continue
                }
            }

            if response.statusCode == 401 || response.statusCode == 403 {
                throw ProviderError.authRequired
            }

            if response.statusCode == 429 {
                let retryAfter = parseRetryAfterSeconds(response.headerValue(for: "Retry-After"))
                if rateLimitRetries == 0,
                   let retryAfter,
                   retryAfter >= 0,
                   retryAfter <= Self.maxAutomaticRetryAfterSeconds {
                    rateLimitRetries += 1
                    try await sleepWithAbort(seconds: retryAfter, abortToken: abortToken)
                    continue
                }
                throw ProviderError.quotaOrRateLimited(retryAfterSeconds: retryAfter)
            }

            let errorBody = await drainNon2xxStreamBody(response.chunks)
            if passThroughClientErrors.contains(response.statusCode) {
                return HTTPByteStreamResponse(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    url: response.url,
                    chunks: AsyncThrowingStream { continuation in
                        if !errorBody.isEmpty {
                            continuation.yield(errorBody)
                        }
                        continuation.finish()
                    }
                )
            }

            throw ProviderError.networkError(
                formatHTTPErrorMessage(statusCode: response.statusCode, body: errorBody, secrets: secrets)
            )
        }
    }

    // MARK: - Helpers

    public static func redactCredentials(in message: String, secrets: [String]) -> String {
        var sanitized = message
        for secret in secrets where !secret.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        // Scrub Bearer tokens even if echoed in modified casing or prefix form.
        if let bearerRegex = try? NSRegularExpression(
            pattern: "(?i)(Bearer\\s+)[^\\s\"',;]+",
            options: []
        ) {
            let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
            sanitized = bearerRegex.stringByReplacingMatches(
                in: sanitized,
                options: [],
                range: range,
                withTemplate: "$1[REDACTED]"
            )
        }
        return sanitized
    }

    private func preparePinnedRequest(
        _ request: URLRequest,
        bearerToken: String?
    ) throws -> URLRequest {
        guard let url = request.url, let targetOrigin = CanonicalOrigin(url: url) else {
            throw ProviderError.networkError("Request URL missing valid canonical origin.")
        }

        guard targetOrigin == pinnedOrigin else {
            var scrubbed = request
            OriginRedirectPolicy.stripSensitiveHeaders(from: &scrubbed)
            throw ProviderError.crossOriginRedirectRefused(
                fromOrigin: pinnedOrigin.originString,
                toOrigin: targetOrigin.originString,
                statusCode: 0
            )
        }

        // Reject credentials embedded in URL user/password components.
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           components.user != nil || components.password != nil {
            throw ProviderError.networkError("Credentials in request URL userinfo are prohibited.")
        }

        var pinned = request
        if let rawToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawToken.isEmpty {
            pinned.setValue("Bearer \(rawToken)", forHTTPHeaderField: "Authorization")
        }
        return pinned
    }

    private func parseRetryAfterSeconds(_ rawHeader: String?) -> TimeInterval? {
        guard let rawHeader else {
            return nil
        }
        let trimmed = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if let seconds = Double(trimmed), seconds.isFinite {
            return seconds >= 0 ? min(seconds, Double(Int32.max)) : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let retryDate = formatter.date(from: trimmed) {
            let delta = retryDate.timeIntervalSince(now())
            return min(max(0, delta), Double(Int32.max))
        }
        return nil
    }

    private func collectSecrets(bearerToken: String?, extra: [String]) -> [String] {
        var list = configuredRedactedSecrets
        if let trimmed = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            list.append(trimmed)
        }
        for secret in extra {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                list.append(trimmed)
            }
        }
        return list
    }

    private func performWithCancellation<T: Sendable>(
        abortToken: AbortToken,
        secrets: [String],
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task {
            try await operation()
        }
        let cancelAbort = abortToken.onAbortCancellable {
            task.cancel()
        }
        defer { cancelAbort() }

        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let providerError as ProviderError {
            if abortToken.isAborted || Task.isCancelled {
                throw ProviderError.cancelled
            }
            throw sanitizeProviderError(providerError, secrets: secrets)
        } catch is CancellationError {
            throw ProviderError.cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw ProviderError.cancelled
        } catch {
            if abortToken.isAborted || Task.isCancelled {
                throw ProviderError.cancelled
            }
            let message = Self.redactCredentials(
                in: String(describing: error),
                secrets: secrets
            )
            throw ProviderError.networkError(message)
        }
    }

    private func sleepWithAbort(seconds: TimeInterval, abortToken: AbortToken) async throws {
        try abortToken.throwIfAborted()
        try Task.checkCancellation()
        guard seconds > 0 else {
            return
        }
        let sleepTask = Task {
            try await sleep(seconds)
        }
        let cancelAbort = abortToken.onAbortCancellable {
            sleepTask.cancel()
        }
        defer { cancelAbort() }
        do {
            try await withTaskCancellationHandler {
                try await sleepTask.value
            } onCancel: {
                sleepTask.cancel()
            }
        } catch {
            throw ProviderError.cancelled
        }
        try abortToken.throwIfAborted()
        try Task.checkCancellation()
    }

    private func wrapStreamWithAbortAndRedaction(
        response: HTTPByteStreamResponse,
        abortToken: AbortToken,
        secrets: [String]
    ) -> HTTPByteStreamResponse {
        let upstream = response.chunks
        let wrapped = AsyncThrowingStream<Data, Error> { continuation in
            let forwardTask = Task {
                do {
                    for try await chunk in upstream {
                        if abortToken.isAborted || Task.isCancelled {
                            continuation.finish(throwing: ProviderError.cancelled)
                            return
                        }
                        continuation.yield(chunk)
                    }
                    if abortToken.isAborted || Task.isCancelled {
                        continuation.finish(throwing: ProviderError.cancelled)
                        return
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: ProviderError.cancelled)
                } catch let urlError as URLError where urlError.code == .cancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                } catch let providerError as ProviderError {
                    if abortToken.isAborted || Task.isCancelled {
                        continuation.finish(throwing: ProviderError.cancelled)
                    } else {
                        continuation.finish(throwing: sanitizeProviderError(providerError, secrets: secrets))
                    }
                } catch {
                    if abortToken.isAborted || Task.isCancelled {
                        continuation.finish(throwing: ProviderError.cancelled)
                    } else {
                        let msg = Self.redactCredentials(in: String(describing: error), secrets: secrets)
                        continuation.finish(throwing: ProviderError.networkError(msg))
                    }
                }
            }
            let cancelAbort = abortToken.onAbortCancellable {
                forwardTask.cancel()
            }
            continuation.onTermination = { _ in
                cancelAbort()
                forwardTask.cancel()
            }
        }

        return HTTPByteStreamResponse(
            statusCode: response.statusCode,
            headers: response.headers,
            url: response.url,
            chunks: wrapped
        )
    }

    private func drainNon2xxStreamBody(_ chunks: AsyncThrowingStream<Data, Error>) async -> Data {
        var collected = Data()
        do {
            for try await chunk in chunks {
                let remaining = max(0, 8_192 - collected.count)
                if remaining > 0 {
                    collected.append(chunk.prefix(remaining))
                }
                if collected.count >= 8_192 {
                    break
                }
            }
        } catch {
            // Best-effort error snippet extraction.
        }
        return collected
    }

    private func formatHTTPErrorMessage(statusCode: Int, body: Data, secrets: [String]) -> String {
        guard !body.isEmpty,
              let rawSnippet = String(data: body.prefix(512), encoding: .utf8) else {
            return "HTTP \(statusCode)"
        }
        let compact = rawSnippet
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !compact.isEmpty else {
            return "HTTP \(statusCode)"
        }
        let redacted = Self.redactCredentials(in: compact, secrets: secrets)
        let truncated = redacted.count > 240 ? String(redacted.prefix(240)) + "…" : redacted
        return "HTTP \(statusCode): \(truncated)"
    }

    private func sanitizeProviderError(_ error: ProviderError, secrets: [String]) -> ProviderError {
        switch error {
        case .networkError(let msg):
            return .networkError(Self.redactCredentials(in: msg, secrets: secrets))
        case .invalidStructuredOutput(let msg):
            return .invalidStructuredOutput(Self.redactCredentials(in: msg, secrets: secrets))
        default:
            return error
        }
    }
}
