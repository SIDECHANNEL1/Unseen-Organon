import Darwin
import Foundation
import SkydiveCore

public enum ProviderConfigurationStoreError: Error, LocalizedError, Sendable, Equatable {
    case invalidFileURL(String)
    case symbolicLinkRejected(String)
    case nonRegularFileRejected(String)
    case unsafeFileOwnership(expectedUID: UInt32, actualUID: UInt32)
    case unsafeFilePermissions(posixMode: UInt16)
    case fileTooLarge(byteCount: Int)
    case corruptConfigurationData(String)
    case unsupportedSchemaVersion(Int)
    case credentialsProhibitedInConfiguration(String)
    case invalidEndpointConfiguration(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFileURL(let detail):
            return "Invalid provider configuration path: \(detail)"
        case .symbolicLinkRejected(let path):
            return "Refusing symbolic link at provider configuration path: \(path)"
        case .nonRegularFileRejected(let path):
            return "Provider configuration path is not a regular file: \(path)"
        case .unsafeFileOwnership(let expectedUID, let actualUID):
            return "Provider configuration file owner UID \(actualUID) does not match process UID \(expectedUID)."
        case .unsafeFilePermissions(let posixMode):
            return String(format: "Provider configuration file has unsafe POSIX mode 0%03o (expected 0600).", posixMode)
        case .fileTooLarge(let byteCount):
            return "Provider configuration file exceeds size limit (\(byteCount) bytes)."
        case .corruptConfigurationData(let detail):
            return "Corrupt provider configuration JSON: \(detail)"
        case .unsupportedSchemaVersion(let version):
            return "Unsupported provider configuration schemaVersion \(version)."
        case .credentialsProhibitedInConfiguration(let detail):
            return "Credentials are prohibited in provider configuration JSON: \(detail)"
        case .invalidEndpointConfiguration(let detail):
            return "Invalid endpoint configuration: \(detail)"
        case .ioFailure(let detail):
            return "Provider configuration I/O failure: \(detail)"
        }
    }
}

public struct PersistedProviderConfigurationSnapshot: Sendable, Equatable {
    public var savedSelection: SavedModelSelection?
    public var endpoints: [EndpointConfiguration]

    public init(
        savedSelection: SavedModelSelection? = nil,
        endpoints: [EndpointConfiguration] = []
    ) {
        self.savedSelection = savedSelection
        self.endpoints = endpoints
    }
}

private struct PersistedConfigurationDocument: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var savedSelection: SavedModelSelection?
    var endpoints: [EndpointConfiguration]
}

/// Fail-closed `0600` JSON persistence for model selection and non-secret endpoint configurations
/// (`DESIGN.md` §3.2, §6.3, §6.4; `M1_PLAN.md` §2.5, §3.2 WS-8).
///
/// - First launch (`savedSelection == nil`) leaves on-device `AppleFMBackend` as the out-of-box default.
/// - Passive local presets (`LM Studio`, `Ollama`, `MLX LM`) are never pre-selected or auto-populated.
/// - Zero credential bytes are stored or accepted in this file; API keys live solely in `KeychainSecretStore`.
public actor ProviderConfigurationStore: ProviderConfigurationStoring {
    public static let currentSchemaVersion = 1
    public static let maxConfigurationFileBytes = 1_048_576 // 1 MiB

    private static let allowedRootKeys: Set<String> = [
        "schemaVersion",
        "savedSelection",
        "endpoints"
    ]

    private static let allowedEndpointKeys: Set<String> = [
        "id",
        "displayName",
        "preset",
        "baseURLString",
        "apiStyle",
        "modelIdentifier",
        "visionOverride",
        "structuredJSONOverride",
        "externalRouteAcknowledged",
        "modelSpeedTier",
        "vertexProjectID",
        "vertexLocation",
        "openCodeProviderID"
    ]

    private static let prohibitedCredentialKeyFragments: [String] = [
        "apikey",
        "api_key",
        "api-key",
        "secret",
        "password",
        "passwd",
        "token",
        "bearer",
        "authorization",
        "credential",
        "privatekey",
        "private_key"
    ]

    private static let prohibitedURLQueryNames: Set<String> = [
        "key",
        "apikey",
        "api_key",
        "api-key",
        "token",
        "access_token",
        "refresh_token",
        "secret",
        "client_secret",
        "password",
        "auth",
        "authorization",
        "bearer"
    ]

    public nonisolated let fileURL: URL
    private var recordedLoadError: ProviderConfigurationStoreError?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultConfigurationFileURL()
    }

    public static func defaultConfigurationFileURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)

        return appSupport
            .appendingPathComponent("Skydive", isDirectory: true)
            .appendingPathComponent("provider-configuration.json", isDirectory: false)
    }

    /// Returns the most recent validation or I/O error encountered by `loadSavedSelection()` / `loadEndpoints()`,
    /// or `nil` when the file was either cleanly absent (first launch) or valid.
    public func lastLoadError() -> ProviderConfigurationStoreError? {
        recordedLoadError
    }

    public func lastLoadErrorDescription() async -> String? {
        recordedLoadError?.localizedDescription
    }

    /// Resolves the effective startup selection: `.appleFoundationModels` on first launch (`nil` saved selection),
    /// or the user's persisted explicit choice across launches.
    public func effectiveSelection() async -> SavedModelSelection {
        await loadSavedSelection() ?? .appleFoundationModels
    }

    // MARK: - ProviderConfigurationStoring

    private func readSavedSelectionResult() -> PersistedSelectionLoadResult {
        do {
            let snapshot = try readDiskSnapshotIfPresent()
            recordedLoadError = nil
            return PersistedSelectionLoadResult(selection: snapshot?.savedSelection, errorDescription: nil)
        } catch let storeError as ProviderConfigurationStoreError {
            recordedLoadError = storeError
            return PersistedSelectionLoadResult(selection: nil, errorDescription: storeError.localizedDescription)
        } catch {
            let wrapped = ProviderConfigurationStoreError.ioFailure(String(describing: error))
            recordedLoadError = wrapped
            return PersistedSelectionLoadResult(selection: nil, errorDescription: wrapped.localizedDescription)
        }
    }

    private func readEndpointsResult() -> PersistedEndpointsLoadResult {
        do {
            let snapshot = try readDiskSnapshotIfPresent()
            recordedLoadError = nil
            return PersistedEndpointsLoadResult(endpoints: snapshot?.endpoints ?? [], errorDescription: nil)
        } catch let storeError as ProviderConfigurationStoreError {
            recordedLoadError = storeError
            return PersistedEndpointsLoadResult(endpoints: [], errorDescription: storeError.localizedDescription)
        } catch {
            let wrapped = ProviderConfigurationStoreError.ioFailure(String(describing: error))
            recordedLoadError = wrapped
            return PersistedEndpointsLoadResult(endpoints: [], errorDescription: wrapped.localizedDescription)
        }
    }

    public func loadSavedSelectionResult() async -> PersistedSelectionLoadResult {
        readSavedSelectionResult()
    }

    public func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
        readEndpointsResult()
    }

    public func loadSavedSelection() async -> SavedModelSelection? {
        readSavedSelectionResult().selection
    }

    public func saveSelection(_ selection: SavedModelSelection) async throws {
        try Self.validateTargetFileURL(fileURL)
        let existing = try readDiskSnapshotIfPresent()
        let updated = PersistedConfigurationDocument(
            schemaVersion: Self.currentSchemaVersion,
            savedSelection: selection,
            endpoints: existing?.endpoints ?? []
        )
        try writeDocumentAtomically0600(updated)
        recordedLoadError = nil
    }

    public func loadEndpoints() async -> [EndpointConfiguration] {
        readEndpointsResult().endpoints
    }

    public func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
        try Self.validateTargetFileURL(fileURL)
        try Self.validateEndpointsList(endpoints)
        let existing = try readDiskSnapshotIfPresent()
        let updated = PersistedConfigurationDocument(
            schemaVersion: Self.currentSchemaVersion,
            savedSelection: existing?.savedSelection,
            endpoints: endpoints
        )
        try writeDocumentAtomically0600(updated)
        recordedLoadError = nil
    }

    /// Explicitly validates and loads the persisted configuration snapshot, throwing typed
    /// `ProviderConfigurationStoreError`s on corrupt, tampered, or unsafe files.
    public func loadValidatedSnapshot() throws -> PersistedProviderConfigurationSnapshot {
        let snapshot = try readDiskSnapshotIfPresent()
        recordedLoadError = nil
        return snapshot ?? PersistedProviderConfigurationSnapshot(savedSelection: nil, endpoints: [])
    }

    // MARK: - Static Path & Credential Safety Validation

    public static func validateEndpointURLString(_ rawURLString: String) -> ProviderConfigurationStoreError? {
        let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalidEndpointConfiguration("Endpoint baseURLString must not be empty.")
        }

        if containsProhibitedSecretLiteral(trimmed) {
            return .credentialsProhibitedInConfiguration("Secret or bearer token literal detected in endpoint baseURLString.")
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return .invalidEndpointConfiguration("Endpoint baseURLString must be a valid http or https URL.")
        }

        if components.user != nil || components.password != nil {
            return .credentialsProhibitedInConfiguration("Credentials in endpoint URL userinfo are prohibited.")
        }

        if let queryItems = components.queryItems {
            for item in queryItems {
                let lowerName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if prohibitedURLQueryNames.contains(lowerName) {
                    return .credentialsProhibitedInConfiguration(
                        "Credential query parameter '\(item.name)' is prohibited in endpoint URL."
                    )
                }
            }
        }

        guard CanonicalOrigin(urlString: trimmed) != nil else {
            return .invalidEndpointConfiguration("Endpoint URL does not resolve to a valid canonical origin.")
        }

        return nil
    }

    static func validateTargetFileURL(_ url: URL) throws {
        guard url.isFileURL else {
            throw ProviderConfigurationStoreError.invalidFileURL("Configuration URL must use the file:// scheme.")
        }

        if url.hasDirectoryPath {
            throw ProviderConfigurationStoreError.invalidFileURL("Configuration URL must reference a file, not a directory.")
        }

        let rawComponents = url.pathComponents
        guard !rawComponents.isEmpty, rawComponents != ["/"] else {
            throw ProviderConfigurationStoreError.invalidFileURL("Configuration path must not be empty or root '/'.")
        }

        if rawComponents.contains("..") {
            throw ProviderConfigurationStoreError.invalidFileURL("Parent path traversal ('..') is prohibited.")
        }

        let path = url.path
        guard !path.isEmpty, path != "/" else {
            throw ProviderConfigurationStoreError.invalidFileURL("Configuration path must not be empty or '/'.")
        }

        let fileName = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else {
            throw ProviderConfigurationStoreError.invalidFileURL("Invalid configuration filename.")
        }

        let parentPath = url.deletingLastPathComponent().path
        guard !parentPath.isEmpty else {
            throw ProviderConfigurationStoreError.invalidFileURL("Missing parent directory path.")
        }

        // Reject symlinked leaf parent directories (exempting macOS system root symlinks `/tmp` and `/var`).
        if parentPath != "/tmp" && parentPath != "/var" {
            var parentStat = Darwin.stat()
            if Darwin.lstat(parentPath, &parentStat) == 0 {
                let parentType = parentStat.st_mode & S_IFMT
                if parentType == S_IFLNK {
                    throw ProviderConfigurationStoreError.symbolicLinkRejected(parentPath)
                }
                if parentType != S_IFDIR {
                    throw ProviderConfigurationStoreError.invalidFileURL(
                        "Parent path '\(parentPath)' exists and is not a directory."
                    )
                }
            }
        }
    }

    public static func validateModelIdentifier(_ rawModelID: String) -> ProviderConfigurationStoreError? {
        if containsProhibitedSecretLiteral(rawModelID) {
            return .credentialsProhibitedInConfiguration(
                "Secret or token literal detected in model identifier."
            )
        }
        if rawModelID.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }) {
            return .invalidEndpointConfiguration(
                "Model identifier must not contain whitespace or control characters."
            )
        }
        return nil
    }

    public static func validateEndpointConfiguration(_ endpoint: EndpointConfiguration) -> ProviderConfigurationStoreError? {
        if endpoint.preset == .appleFoundationModels {
            return .invalidEndpointConfiguration(
                "Apple Foundation Models cannot be stored as an HTTP EndpointConfiguration entry."
            )
        }
        if let modelError = validateModelIdentifier(endpoint.modelIdentifier) {
            return modelError
        }
        if containsProhibitedSecretLiteral(endpoint.displayName)
            || (endpoint.vertexProjectID.map(containsProhibitedSecretLiteral) ?? false)
            || (endpoint.vertexLocation.map(containsProhibitedSecretLiteral) ?? false)
            || (endpoint.openCodeProviderID.map(containsProhibitedSecretLiteral) ?? false) {
            return .credentialsProhibitedInConfiguration(
                "Credential literal detected in endpoint metadata fields."
            )
        }
        if endpoint.preset.requiresEmptyBaseURL {
            let trimmedURL = endpoint.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            if containsProhibitedSecretLiteral(trimmedURL) {
                return .credentialsProhibitedInConfiguration(
                    "Credential literal detected in runtime endpoint fields."
                )
            }
            if !trimmedURL.isEmpty {
                return .invalidEndpointConfiguration(
                    "Runtime preset '\(endpoint.preset.rawValue)' must have an empty baseURLString."
                )
            }
            if endpoint.preset == .openCodeCLI, let prov = endpoint.openCodeProviderID, !prov.isEmpty {
                if prov.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) {
                    return .invalidEndpointConfiguration("OpenCode provider ID must not contain whitespace or control characters.")
                }
            }
        } else if endpoint.preset == .geminiVertexADC {
            let trimmedURL = endpoint.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedURL.isEmpty, let urlError = validateEndpointURLString(trimmedURL) {
                return urlError
            }
            let proj = (endpoint.vertexProjectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let loc = (endpoint.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !proj.isEmpty, !loc.isEmpty else {
                return .invalidEndpointConfiguration("Vertex AI (ADC) requires vertexProjectID and vertexLocation.")
            }
            guard GeminiVertexBackend.isValidVertexProjectID(proj),
                  GeminiVertexBackend.resolveOrigin(authMode: .vertexAIADC(projectID: proj, location: loc), configuration: endpoint) != nil else {
                return .invalidEndpointConfiguration("Vertex AI (ADC) projectID, location, or baseURLString is invalid.")
            }
        } else {
            if let urlError = validateEndpointURLString(endpoint.baseURLString) {
                return urlError
            }
            if endpoint.preset.requiresHTTPS,
               CanonicalOrigin(urlString: endpoint.baseURLString)?.scheme != "https" {
                return .invalidEndpointConfiguration(
                    "Preset '\(endpoint.preset.rawValue)' requires an https:// base URL."
                )
            }
        }
        return nil
    }

    static func validateEndpointsList(_ endpoints: [EndpointConfiguration]) throws {
        var seenIDs: Set<UUID> = []
        seenIDs.reserveCapacity(endpoints.count)

        for endpoint in endpoints {
            if !seenIDs.insert(endpoint.id).inserted {
                throw ProviderConfigurationStoreError.invalidEndpointConfiguration(
                    "Duplicate endpoint configuration ID \(endpoint.id.uuidString)."
                )
            }
            if let error = validateEndpointConfiguration(endpoint) {
                throw error
            }
        }
    }

    // MARK: - Secure POSIX Read & Atomic 0600 Write

    private func readDiskSnapshotIfPresent() throws -> PersistedProviderConfigurationSnapshot? {
        try Self.validateTargetFileURL(fileURL)
        let path = fileURL.path

        var st = Darwin.stat()
        if Darwin.lstat(path, &st) != 0 {
            let err = Darwin.errno
            if err == ENOENT {
                return nil
            }
            throw ProviderConfigurationStoreError.ioFailure(
                "lstat failed for '\(path)' (errno \(err))."
            )
        }

        try Self.verifySafeRegularFileStat(st, path: path)

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = Darwin.errno
            if err == ELOOP {
                throw ProviderConfigurationStoreError.symbolicLinkRejected(path)
            }
            throw ProviderConfigurationStoreError.ioFailure(
                "open failed for '\(path)' (errno \(err))."
            )
        }
        defer {
            _ = Darwin.close(fd)
        }

        var openedStat = Darwin.stat()
        guard Darwin.fstat(fd, &openedStat) == 0 else {
            throw ProviderConfigurationStoreError.ioFailure("fstat failed (errno \(Darwin.errno)).")
        }
        try Self.verifySafeRegularFileStat(openedStat, path: path)

        let data = try Self.readAllBytes(fromFD: fd, maxBytes: Self.maxConfigurationFileBytes)
        return try Self.decodeAndValidateDocumentData(data)
    }

    private func writeDocumentAtomically0600(_ document: PersistedConfigurationDocument) throws {
        try Self.validateTargetFileURL(fileURL)
        try Self.validateEndpointsList(document.endpoints)

        let destPath = fileURL.path
        let parentURL = fileURL.deletingLastPathComponent()
        let parentPath = parentURL.path

        // Refuse to clobber or traverse an existing symlink or non-regular file at destPath.
        var existingStat = Darwin.stat()
        if Darwin.lstat(destPath, &existingStat) == 0 {
            let fileType = existingStat.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw ProviderConfigurationStoreError.symbolicLinkRejected(destPath)
            }
            if fileType != S_IFREG {
                throw ProviderConfigurationStoreError.nonRegularFileRejected(destPath)
            }
            let expectedUID = Darwin.geteuid()
            if existingStat.st_uid != expectedUID {
                throw ProviderConfigurationStoreError.unsafeFileOwnership(
                    expectedUID: expectedUID,
                    actualUID: existingStat.st_uid
                )
            }
        } else if Darwin.errno != ENOENT {
            throw ProviderConfigurationStoreError.ioFailure(
                "lstat failed on destination '\(destPath)' (errno \(Darwin.errno))."
            )
        }

        try ensureParentDirectoryExists0700(parentURL: parentURL, parentPath: parentPath)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encodedData: Data
        do {
            encodedData = try encoder.encode(document)
        } catch {
            throw ProviderConfigurationStoreError.corruptConfigurationData(String(describing: error))
        }

        guard encodedData.count <= Self.maxConfigurationFileBytes else {
            throw ProviderConfigurationStoreError.fileTooLarge(byteCount: encodedData.count)
        }

        let tempFileURL = parentURL.appendingPathComponent(
            ".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)",
            isDirectory: false
        )
        let tempPath = tempFileURL.path

        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw ProviderConfigurationStoreError.ioFailure(
                "Failed to create 0600 temporary file (errno \(Darwin.errno))."
            )
        }

        var tempClosed = false
        var tempRenamed = false
        defer {
            if !tempClosed {
                _ = Darwin.close(fd)
            }
            if !tempRenamed {
                _ = Darwin.unlink(tempPath)
            }
        }

        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw ProviderConfigurationStoreError.ioFailure(
                "fchmod(0600) failed (errno \(Darwin.errno))."
            )
        }

        try encodedData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return
            }
            var bytesRemaining = rawBuffer.count
            var offset = 0
            while bytesRemaining > 0 {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), bytesRemaining)
                if written < 0 {
                    if Darwin.errno == EINTR {
                        continue
                    }
                    throw ProviderConfigurationStoreError.ioFailure(
                        "write failed (errno \(Darwin.errno))."
                    )
                }
                offset += written
                bytesRemaining -= written
            }
        }

        guard Darwin.fsync(fd) == 0 else {
            throw ProviderConfigurationStoreError.ioFailure(
                "fsync failed (errno \(Darwin.errno))."
            )
        }

        tempClosed = true
        guard Darwin.close(fd) == 0 else {
            throw ProviderConfigurationStoreError.ioFailure(
                "close failed (errno \(Darwin.errno))."
            )
        }

        // Re-check destination immediately before atomic rename.
        var preRenameStat = Darwin.stat()
        if Darwin.lstat(destPath, &preRenameStat) == 0 {
            let destType = preRenameStat.st_mode & S_IFMT
            if destType == S_IFLNK {
                throw ProviderConfigurationStoreError.symbolicLinkRejected(destPath)
            }
            if destType != S_IFREG {
                throw ProviderConfigurationStoreError.nonRegularFileRejected(destPath)
            }
        }

        guard Darwin.rename(tempPath, destPath) == 0 else {
            throw ProviderConfigurationStoreError.ioFailure(
                "rename failed (errno \(Darwin.errno))."
            )
        }
        tempRenamed = true
    }

    private func ensureParentDirectoryExists0700(parentURL: URL, parentPath: String) throws {
        var parentStat = Darwin.stat()
        if Darwin.lstat(parentPath, &parentStat) == 0 {
            let parentType = parentStat.st_mode & S_IFMT
            if parentType == S_IFLNK && parentPath != "/tmp" && parentPath != "/var" {
                throw ProviderConfigurationStoreError.symbolicLinkRejected(parentPath)
            }
            if parentType != S_IFDIR && parentType != S_IFLNK {
                throw ProviderConfigurationStoreError.invalidFileURL(
                    "Parent path '\(parentPath)' is not a directory."
                )
            }
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(parentPath, mode_t(0o700))
        } catch {
            throw ProviderConfigurationStoreError.ioFailure(
                "Failed to create configuration directory '\(parentPath)': \(error)"
            )
        }
    }

    private static func verifySafeRegularFileStat(_ st: Darwin.stat, path: String) throws {
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw ProviderConfigurationStoreError.symbolicLinkRejected(path)
        }
        guard fileType == S_IFREG else {
            throw ProviderConfigurationStoreError.nonRegularFileRejected(path)
        }

        let expectedUID = Darwin.geteuid()
        guard st.st_uid == expectedUID else {
            throw ProviderConfigurationStoreError.unsafeFileOwnership(
                expectedUID: expectedUID,
                actualUID: st.st_uid
            )
        }

        let posixPermissions = UInt16(st.st_mode & 0o777)
        // Fail closed if group or world has any read, write, or execute permission bits, or if owner execute bit is set.
        if (posixPermissions & 0o177) != 0 {
            throw ProviderConfigurationStoreError.unsafeFilePermissions(posixMode: posixPermissions)
        }

        if st.st_size < 0 || Int(st.st_size) > maxConfigurationFileBytes {
            throw ProviderConfigurationStoreError.fileTooLarge(byteCount: Int(max(0, st.st_size)))
        }
    }

    private static func readAllBytes(fromFD fd: Int32, maxBytes: Int) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8_192)

        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { rawPtr -> Int in
                guard let base = rawPtr.baseAddress else {
                    return 0
                }
                return Darwin.read(fd, base, rawPtr.count)
            }
            if bytesRead < 0 {
                if Darwin.errno == EINTR {
                    continue
                }
                throw ProviderConfigurationStoreError.ioFailure(
                    "read failed (errno \(Darwin.errno))."
                )
            }
            if bytesRead == 0 {
                break
            }
            if buffer.count + bytesRead > maxBytes {
                throw ProviderConfigurationStoreError.fileTooLarge(byteCount: buffer.count + bytesRead)
            }
            buffer.append(contentsOf: chunk[0..<bytesRead])
        }

        return buffer
    }

    private static func decodeAndValidateDocumentData(_ data: Data) throws -> PersistedProviderConfigurationSnapshot {
        guard !data.isEmpty else {
            throw ProviderConfigurationStoreError.corruptConfigurationData("Configuration file is empty.")
        }

        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ProviderConfigurationStoreError.corruptConfigurationData(String(describing: error))
        }

        guard let rootDict = rawObject as? [String: Any] else {
            throw ProviderConfigurationStoreError.corruptConfigurationData("Root JSON value must be an object.")
        }

        for key in rootDict.keys {
            if isProhibitedCredentialKey(key) {
                throw ProviderConfigurationStoreError.credentialsProhibitedInConfiguration(
                    "Root key '\(key)' is prohibited."
                )
            }
            if !allowedRootKeys.contains(key) {
                throw ProviderConfigurationStoreError.corruptConfigurationData(
                    "Unexpected root key '\(key)' in provider configuration."
                )
            }
        }

        if let rawEndpoints = rootDict["endpoints"] {
            guard let endpointArray = rawEndpoints as? [Any] else {
                throw ProviderConfigurationStoreError.corruptConfigurationData(
                    "'endpoints' field must be a JSON array."
                )
            }
            for item in endpointArray {
                guard let endpointDict = item as? [String: Any] else {
                    throw ProviderConfigurationStoreError.corruptConfigurationData(
                        "Each entry in 'endpoints' must be a JSON object."
                    )
                }
                for key in endpointDict.keys {
                    if isProhibitedCredentialKey(key) {
                        throw ProviderConfigurationStoreError.credentialsProhibitedInConfiguration(
                            "Endpoint key '\(key)' is prohibited."
                        )
                    }
                    if !allowedEndpointKeys.contains(key) {
                        throw ProviderConfigurationStoreError.corruptConfigurationData(
                            "Unexpected endpoint key '\(key)' in provider configuration."
                        )
                    }
                }
            }
        }

        let decoded: PersistedConfigurationDocument
        do {
            decoded = try JSONDecoder().decode(PersistedConfigurationDocument.self, from: data)
        } catch {
            throw ProviderConfigurationStoreError.corruptConfigurationData(String(describing: error))
        }

        guard decoded.schemaVersion == currentSchemaVersion else {
            throw ProviderConfigurationStoreError.unsupportedSchemaVersion(decoded.schemaVersion)
        }

        try validateEndpointsList(decoded.endpoints)

        return PersistedProviderConfigurationSnapshot(
            savedSelection: decoded.savedSelection,
            endpoints: decoded.endpoints
        )
    }

    private static func isProhibitedCredentialKey(_ key: String) -> Bool {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "key" || lower == "auth" || lower == "credentials" {
            return true
        }
        return prohibitedCredentialKeyFragments.contains { lower.contains($0) }
    }

    private static let caseInsensitiveSecretPrefixes: [String] = [
        "sk-ant-",
        "sk-",
        "ghp_",
        "gho_",
        "xoxb-"
    ]

    private static let caseSensitiveSecretPrefixes: [String] = [
        "AIza",
        "eyJ"
    ]

    private static func containsProhibitedSecretLiteral(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("bearer ") {
            return true
        }
        if caseInsensitiveSecretPrefixes.contains(where: { hasBoundaryAnchoredPrefix($0, in: lower) }) {
            return true
        }
        if caseSensitiveSecretPrefixes.contains(where: { hasBoundaryAnchoredPrefix($0, in: text) }) {
            return true
        }
        return false
    }

    private static func hasBoundaryAnchoredPrefix(_ prefix: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: prefix, range: searchStart..<text.endIndex) {
            if range.lowerBound == text.startIndex {
                return true
            }
            let prev = text[text.index(before: range.lowerBound)]
            if !prev.isLetter && !prev.isNumber {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }
}
