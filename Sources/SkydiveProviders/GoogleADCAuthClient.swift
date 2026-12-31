import CryptoKit
import Darwin
import Foundation
import Security
import SkydiveCore

public struct GoogleADCAccessToken: Sendable, Equatable {
    public var accessToken: String
    public var expiresAt: Date
    public var quotaProjectID: String?
    public var defaultProjectID: String?
    public var resolvedScopes: [String]
    public var credentialType: String
    public var principalHint: String?
    public var credentialSourceLabel: String

    public init(accessToken: String, expiresAt: Date, quotaProjectID: String? = nil, defaultProjectID: String? = nil, resolvedScopes: [String] = [], credentialType: String, principalHint: String? = nil, credentialSourceLabel: String) {
        self.accessToken = accessToken; self.expiresAt = expiresAt; self.quotaProjectID = quotaProjectID
        self.defaultProjectID = defaultProjectID; self.resolvedScopes = resolvedScopes; self.credentialType = credentialType
        self.principalHint = principalHint; self.credentialSourceLabel = credentialSourceLabel
    }
}

/// Narrow DESIGN.md §1.3 / §3.2 Google Vertex AI ADC client operating strictly in memory.
/// Never reads ADC files at initialization and never persists access tokens to disk.
public actor GoogleADCAuthClient {
    public static let maxADCFileBytes = 262_144
    public static let defaultTokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    public static let cloudPlatformScope = "https://www.googleapis.com/auth/cloud-platform"

    private static let allowedTokenURLs: Set<String> = [
        "https://oauth2.googleapis.com/token",
        "https://www.googleapis.com/oauth2/v4/token"
    ]
    private static let rsaEncryptionOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]

    private let transport: (any HTTPTransport)?
    private let adcFileURLOverride: URL?
    private let environment: [String: String]
    private let homeDirectory: URL
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date
    private struct ADCCredentialFingerprint: Sendable, Equatable {
        let resolvedPath: String
        let deviceID: dev_t
        let inodeNumber: ino_t
        let fileSize: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let sha256Digest: Data
    }

    private var cachedToken: GoogleADCAccessToken?
    private var cachedFingerprint: ADCCredentialFingerprint?
    internal var onAfterTokenParseBeforePostExchangeReloadForTesting: (@Sendable () -> Void)?
    internal var onAfterTokenResolvedForTesting: (@Sendable () -> Void)?

    internal func setOnAfterTokenParseBeforePostExchangeReloadForTesting(_ hook: (@Sendable () -> Void)?) {
        onAfterTokenParseBeforePostExchangeReloadForTesting = hook
    }

    internal func setOnAfterTokenResolvedForTesting(_ hook: (@Sendable () -> Void)?) {
        onAfterTokenResolvedForTesting = hook
    }

    public init(
        transport: (any HTTPTransport)? = nil,
        adcFileURLOverride: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport; self.adcFileURLOverride = adcFileURLOverride
        self.environment = environment; self.homeDirectory = homeDirectory
        self.sleep = sleep; self.now = now
    }

    public func inspectStatus(projectID: String, location: String, abortToken: AbortToken = .never) throws -> VertexADCStatusSummary {
        try abortToken.throwIfAborted(); try Task.checkCancellation()
        let resolved: LoadedADCCredential
        do {
            resolved = try Self.loadADCCredential(overrideURL: adcFileURLOverride, environment: environment, homeDirectory: homeDirectory)
        } catch {
            self.cachedToken = nil
            self.cachedFingerprint = nil
            throw error
        }
        if cachedFingerprint != resolved.fingerprint {
            self.cachedToken = nil
            self.cachedFingerprint = nil
        }
        let scopes: [String]
        if let cachedToken, cachedFingerprint == resolved.fingerprint,
           cachedToken.credentialType == resolved.credentialType, !cachedToken.resolvedScopes.isEmpty {
            scopes = cachedToken.resolvedScopes
        } else {
            scopes = (resolved.credentialType == "service_account") ? [Self.cloudPlatformScope] : []
        }
        return Self.makeStatusSummary(
            projectID: projectID, location: location, defaultProjectID: resolved.defaultProjectID,
            quotaProjectID: resolved.quotaProjectID, credentialType: resolved.credentialType,
            principalHint: resolved.principalHint, resolvedScopes: scopes, credentialSourceLabel: resolved.sourceLabel
        )
    }

    public static func makeStatusSummary(
        projectID: String, location: String, defaultProjectID: String?, quotaProjectID: String?,
        credentialType: String, principalHint: String?, resolvedScopes: [String], credentialSourceLabel: String
    ) -> VertexADCStatusSummary {
        let trimmedProject = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProject = !trimmedProject.isEmpty ? trimmedProject : (defaultProjectID ?? "")
        let quotaProject = quotaProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseBilling: String
        if !quotaProject.isEmpty && !effectiveProject.isEmpty && quotaProject != effectiveProject {
            baseBilling = "GCP Billing (Quota: \(quotaProject) / Resource: \(effectiveProject))"
        } else if !quotaProject.isEmpty {
            baseBilling = "GCP Billing (\(quotaProject))"
        } else if !effectiveProject.isEmpty {
            baseBilling = "GCP Billing (\(effectiveProject))"
        } else {
            baseBilling = "GCP Billing (ADC)"
        }
        let notice = resolvedScopes.isEmpty ? "\(baseBilling) — scopes governed by ADC OAuth token" : baseBilling
        return VertexADCStatusSummary(
            projectID: effectiveProject, location: location.trimmingCharacters(in: .whitespacesAndNewlines),
            credentialType: credentialType, principalHint: principalHint,
            resolvedScopes: resolvedScopes, billingProjectNotice: notice, credentialSourceLabel: credentialSourceLabel
        )
    }

    public static func makeStatusSummary(from token: GoogleADCAccessToken, projectID: String, location: String) -> VertexADCStatusSummary {
        makeStatusSummary(
            projectID: projectID, location: location, defaultProjectID: token.defaultProjectID,
            quotaProjectID: token.quotaProjectID, credentialType: token.credentialType,
            principalHint: token.principalHint, resolvedScopes: token.resolvedScopes,
            credentialSourceLabel: token.credentialSourceLabel
        )
    }

    public func resolveAccessToken(abortToken: AbortToken = .never) async throws -> GoogleADCAccessToken {
        try abortToken.throwIfAborted(); try Task.checkCancellation()
        let credential: LoadedADCCredential
        do {
            credential = try Self.loadADCCredential(overrideURL: adcFileURLOverride, environment: environment, homeDirectory: homeDirectory)
        } catch {
            self.cachedToken = nil
            self.cachedFingerprint = nil
            throw error
        }
        if cachedFingerprint != credential.fingerprint {
            self.cachedToken = nil
            self.cachedFingerprint = nil
        }
        if let cachedToken, cachedFingerprint == credential.fingerprint, now() < cachedToken.expiresAt.addingTimeInterval(-60) {
            return cachedToken
        }
        guard let origin = CanonicalOrigin(url: credential.tokenURL) else { throw ProviderError.authRequired }

        let formBody: String
        let redactedSecrets: [String]
        switch credential.kind {
        case .authorizedUser(let clientID, let clientSecret, let refreshToken):
            redactedSecrets = [clientSecret, refreshToken]
            formBody = Self.formEncode([
                ("grant_type", "refresh_token"), ("client_id", clientID),
                ("client_secret", clientSecret), ("refresh_token", refreshToken)
            ])
        case .serviceAccount(let clientEmail, let privateKeyPEM):
            let jwt = try Self.signServiceAccountJWT(
                clientEmail: clientEmail, privateKeyPEM: privateKeyPEM,
                audience: credential.tokenURL.absoluteString, scope: Self.cloudPlatformScope, issuedAt: now()
            )
            redactedSecrets = [privateKeyPEM, jwt]
            formBody = Self.formEncode([
                ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"), ("assertion", jwt)
            ])
        }

        var request = URLRequest(url: credential.tokenURL)
        request.httpMethod = "POST"
        request.httpBody = Data(formBody.utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let client = OriginPinnedHTTPClient(
            pinnedOrigin: origin, transport: transport, sleep: sleep, now: now, redactedSecrets: redactedSecrets
        )
        let response = try await client.send(
            request, bearerToken: nil, additionalRedactedSecrets: redactedSecrets,
            passThroughClientErrors: Set(400...599), abortToken: abortToken
        )
        guard (200...299).contains(response.statusCode) else {
            throw ProviderError.networkError("Google OAuth token endpoint returned HTTP \(response.statusCode).")
        }
        let parsed = try Self.parseTokenResponse(data: response.body, statusCode: response.statusCode, credential: credential, now: now())
        onAfterTokenParseBeforePostExchangeReloadForTesting?()
        try abortToken.throwIfAborted(); try Task.checkCancellation()
        let postExchangeCredential: LoadedADCCredential
        do {
            postExchangeCredential = try Self.loadADCCredential(overrideURL: adcFileURLOverride, environment: environment, homeDirectory: homeDirectory)
        } catch {
            self.cachedToken = nil
            self.cachedFingerprint = nil
            throw ProviderError.authRequired
        }
        guard postExchangeCredential.fingerprint == credential.fingerprint else {
            self.cachedToken = nil
            self.cachedFingerprint = nil
            throw ProviderError.authRequired
        }
        self.cachedToken = parsed
        self.cachedFingerprint = credential.fingerprint
        onAfterTokenResolvedForTesting?()
        return parsed
    }

    // MARK: - ADC Loading (Ancestor Walk + O_NOFOLLOW + 256 KiB Cap)

    private struct LoadedADCCredential: Sendable {
        enum Kind: Sendable {
            case authorizedUser(clientID: String, clientSecret: String, refreshToken: String)
            case serviceAccount(clientEmail: String, privateKeyPEM: String)
        }
        let kind: Kind
        let credentialType: String
        let tokenURL: URL
        let quotaProjectID: String?
        let defaultProjectID: String?
        let principalHint: String?
        let sourceLabel: String
        let fingerprint: ADCCredentialFingerprint
    }

    private static func resolveADCFileLocation(
        overrideURL: URL?,
        environment: [String: String],
        homeDirectory: URL
    ) -> (url: URL, sourceLabel: String) {
        if let overrideURL { return (overrideURL, "Configured ADC File") }
        if let envPath = nonEmpty(environment["GOOGLE_APPLICATION_CREDENTIALS"]) {
            return (URL(fileURLWithPath: envPath, isDirectory: false), "GOOGLE_APPLICATION_CREDENTIALS")
        }
        return (
            homeDirectory.appendingPathComponent(".config/gcloud/application_default_credentials.json", isDirectory: false),
            "~/.config/gcloud/application_default_credentials.json"
        )
    }

    private static func loadADCCredential(
        overrideURL: URL?,
        environment: [String: String],
        homeDirectory: URL
    ) throws -> LoadedADCCredential {
        let (fileURL, sourceLabel) = resolveADCFileLocation(overrideURL: overrideURL, environment: environment, homeDirectory: homeDirectory)
        guard fileURL.isFileURL else { throw ProviderError.authRequired }
        let (data, fingerprint) = try readFileSafely(at: fileURL.path)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = nonEmpty(object["type"] as? String) else { throw ProviderError.authRequired }

        let quotaProject = nonEmpty(object["quota_project_id"] as? String)
        let projectID = nonEmpty(object["project_id"] as? String) ?? quotaProject
        switch type {
        case "authorized_user":
            guard let clientID = nonEmpty(object["client_id"] as? String),
                  let clientSecret = nonEmpty(object["client_secret"] as? String),
                  let refreshToken = nonEmpty(object["refresh_token"] as? String) else { throw ProviderError.authRequired }
            return LoadedADCCredential(
                kind: .authorizedUser(clientID: clientID, clientSecret: clientSecret, refreshToken: refreshToken),
                credentialType: type, tokenURL: defaultTokenURL, quotaProjectID: quotaProject,
                defaultProjectID: projectID, principalHint: nonEmpty(object["account"] as? String),
                sourceLabel: sourceLabel, fingerprint: fingerprint
            )
        case "service_account":
            guard let clientEmail = nonEmpty(object["client_email"] as? String),
                  let privateKey = nonEmpty(object["private_key"] as? String) else { throw ProviderError.authRequired }
            let tokenURL: URL
            if let rawURI = nonEmpty(object["token_uri"] as? String) {
                guard allowedTokenURLs.contains(rawURI), let parsed = URL(string: rawURI) else { throw ProviderError.authRequired }
                tokenURL = parsed
            } else {
                tokenURL = defaultTokenURL
            }
            return LoadedADCCredential(
                kind: .serviceAccount(clientEmail: clientEmail, privateKeyPEM: privateKey),
                credentialType: type, tokenURL: tokenURL, quotaProjectID: quotaProject,
                defaultProjectID: projectID, principalHint: clientEmail,
                sourceLabel: sourceLabel, fingerprint: fingerprint
            )
        default:
            throw ProviderError.authRequired
        }
    }

    private static func readFileSafely(at path: String) throws -> (data: Data, fingerprint: ADCCredentialFingerprint) {
        guard path.hasPrefix("/") else { throw ProviderError.authRequired }
        let rawParts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !rawParts.isEmpty, !rawParts.contains(".."), !rawParts.contains(".") else {
            throw ProviderError.authRequired
        }
        // Canonicalize ONLY macOS root aliases /var -> /private/var and /tmp -> /private/tmp.
        let walkParts = (rawParts[0] == "var" || rawParts[0] == "tmp") ? (["private"] + rawParts) : rawParts
        let ancestors = Array(walkParts.dropLast())
        guard let leafName = walkParts.last else { throw ProviderError.authRequired }

        var currentFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard currentFD >= 0 else { throw ProviderError.authRequired }
        let expectedUID = Darwin.geteuid()

        for component in ancestors {
            let nextFD = Darwin.openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            _ = Darwin.close(currentFD)
            guard nextFD >= 0 else { throw ProviderError.authRequired }
            currentFD = nextFD

            var dirStat = Darwin.stat()
            guard Darwin.fstat(currentFD, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR,
                  dirStat.st_uid == expectedUID || dirStat.st_uid == 0 else {
                _ = Darwin.close(currentFD)
                throw ProviderError.authRequired
            }
            let mode = UInt16(dirStat.st_mode & 0o777)
            if dirStat.st_uid == 0 {
                if (mode & 0o022) != 0 && (dirStat.st_mode & S_ISVTX) == 0 {
                    _ = Darwin.close(currentFD)
                    throw ProviderError.authRequired
                }
            } else if (mode & 0o022) != 0 {
                _ = Darwin.close(currentFD)
                throw ProviderError.authRequired
            }
        }
        defer { _ = Darwin.close(currentFD) }

        let leafFD = Darwin.openat(currentFD, leafName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard leafFD >= 0 else { throw ProviderError.authRequired }
        defer { _ = Darwin.close(leafFD) }

        var st = Darwin.stat()
        guard Darwin.fstat(leafFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= maxADCFileBytes else { throw ProviderError.authRequired }

        var output = Data()
        output.reserveCapacity(Int(st.st_size))
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let bytesRead = Darwin.read(leafFD, &chunk, chunk.count)
            if bytesRead < 0 {
                if Darwin.errno == EINTR { continue }
                throw ProviderError.authRequired
            }
            if bytesRead == 0 { break }
            output.append(chunk, count: bytesRead)
            if output.count > maxADCFileBytes { throw ProviderError.authRequired }
        }
        guard !output.isEmpty else { throw ProviderError.authRequired }
        let fingerprint = ADCCredentialFingerprint(
            resolvedPath: path,
            deviceID: st.st_dev,
            inodeNumber: st.st_ino,
            fileSize: st.st_size,
            modifiedSeconds: st.st_mtimespec.tv_sec,
            modifiedNanoseconds: st.st_mtimespec.tv_nsec,
            sha256Digest: Data(SHA256.hash(data: output))
        )
        return (output, fingerprint)
    }

    private static func parseTokenResponse(
        data: Data,
        statusCode: Int,
        credential: LoadedADCCredential,
        now: Date
    ) throws -> GoogleADCAccessToken {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = nonEmpty(object["access_token"] as? String) else {
            throw ProviderError.networkError("Google OAuth token endpoint returned a malformed token response (HTTP \(statusCode)).")
        }
        let expiresIn = (object["expires_in"] as? NSNumber)?.doubleValue ?? 3_600.0
        let scopes: [String]
        if let rawScope = nonEmpty(object["scope"] as? String) {
            scopes = rawScope.split(whereSeparator: \.isWhitespace).map(String.init)
        } else {
            scopes = (credential.credentialType == "service_account") ? [Self.cloudPlatformScope] : []
        }
        return GoogleADCAccessToken(
            accessToken: token, expiresAt: now.addingTimeInterval(max(60.0, expiresIn)),
            quotaProjectID: credential.quotaProjectID, defaultProjectID: credential.defaultProjectID,
            resolvedScopes: scopes, credentialType: credential.credentialType,
            principalHint: credential.principalHint, credentialSourceLabel: credential.sourceLabel
        )
    }

    // MARK: - RS256 Service Account JWT Signing

    private static func signServiceAccountJWT(
        clientEmail: String,
        privateKeyPEM: String,
        audience: String,
        scope: String,
        issuedAt: Date
    ) throws -> String {
        let pkcs1DER = try extractRSAPKCS1PrivateKeyDER(fromPEM: privateKeyPEM)
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var keyErr: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(pkcs1DER as CFData, attrs as CFDictionary, &keyErr) else {
            throw ProviderError.authRequired
        }
        let iat = Int(issuedAt.timeIntervalSince1970)
        let header = try JSONSerialization.data(withJSONObject: ["alg": "RS256", "typ": "JWT"])
        let claims = try JSONSerialization.data(withJSONObject: ["iss": clientEmail, "scope": scope, "aud": audience, "iat": iat, "exp": iat + 3_600])
        let input = "\(base64URLEncode(header)).\(base64URLEncode(claims))"
        var sigErr: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(secKey, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, &sigErr) as Data? else {
            throw ProviderError.authRequired
        }
        return "\(input).\(base64URLEncode(sig))"
    }

    private static func extractRSAPKCS1PrivateKeyDER(fromPEM pem: String) throws -> Data {
        let normalized = pem.replacingOccurrences(of: "\\n", with: "\n")
        let isPKCS1 = normalized.contains("BEGIN RSA PRIVATE KEY")
        let isPKCS8 = normalized.contains("BEGIN PRIVATE KEY")
        guard isPKCS1 || isPKCS8 else { throw ProviderError.authRequired }
        let body = normalized.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined().filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: body), !der.isEmpty else { throw ProviderError.authRequired }
        return isPKCS1 ? der : try unwrapPKCS8RSAPrivateKey(der)
    }

    internal static func unwrapPKCS8RSAPrivateKey(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        var cursor = 0
        let outer = try readDERNode(bytes: bytes, index: &cursor, endLimit: bytes.count, expectedTag: 0x30)
        guard cursor == bytes.count else { throw ProviderError.authRequired }
        var inner = outer.contentStart
        let version = try readDERNode(bytes: bytes, index: &inner, endLimit: outer.end, expectedTag: 0x02)
        guard Array(bytes[version.contentStart..<version.end]) == [0x00] else { throw ProviderError.authRequired }
        let algSeq = try readDERNode(bytes: bytes, index: &inner, endLimit: outer.end, expectedTag: 0x30)
        var algCursor = algSeq.contentStart
        let oid = try readDERNode(bytes: bytes, index: &algCursor, endLimit: algSeq.end, expectedTag: 0x06)
        guard Array(bytes[oid.contentStart..<oid.end]) == rsaEncryptionOID else { throw ProviderError.authRequired }
        if algCursor < algSeq.end {
            let nullNode = try readDERNode(bytes: bytes, index: &algCursor, endLimit: algSeq.end, expectedTag: 0x05)
            guard nullNode.contentStart == nullNode.end else { throw ProviderError.authRequired }
        }
        guard algCursor == algSeq.end else { throw ProviderError.authRequired }
        let keyOctet = try readDERNode(bytes: bytes, index: &inner, endLimit: outer.end, expectedTag: 0x04)
        guard keyOctet.contentStart < keyOctet.end else { throw ProviderError.authRequired }
        guard inner == outer.end else { throw ProviderError.authRequired }
        return Data(bytes[keyOctet.contentStart..<keyOctet.end])
    }

    private static func readDERNode(bytes: [UInt8], index: inout Int, endLimit: Int, expectedTag: UInt8) throws -> (contentStart: Int, end: Int) {
        guard endLimit <= bytes.count, index < endLimit, bytes[index] == expectedTag else { throw ProviderError.authRequired }
        index += 1
        guard index < endLimit else { throw ProviderError.authRequired }
        let firstLen = Int(bytes[index]); index += 1
        let length: Int
        if (firstLen & 0x80) == 0 {
            length = firstLen
        } else {
            let count = firstLen & 0x7F
            guard count > 0, count <= 4, count <= endLimit - index else { throw ProviderError.authRequired }
            guard bytes[index] != 0x00 else { throw ProviderError.authRequired }
            var parsed = 0
            for _ in 0..<count { parsed = (parsed << 8) | Int(bytes[index]); index += 1 }
            guard parsed >= 0x80 else { throw ProviderError.authRequired }
            length = parsed
        }
        guard length >= 0, length <= endLimit - index else { throw ProviderError.authRequired }
        let start = index; index += length
        return (start, index)
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func formEncode(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return pairs.map { k, v in "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)" }.joined(separator: "&")
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
