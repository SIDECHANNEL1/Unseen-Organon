import Darwin
import Foundation
import SkydiveCore

public struct PersistedCustomInstructionsDocument: Sendable, Equatable, Codable {
    public var schemaVersion: Int
    public var rules: [CustomInstructionRule]

    public init(
        schemaVersion: Int = CustomInstructionStore.currentSchemaVersion,
        rules: [CustomInstructionRule] = []
    ) {
        self.schemaVersion = schemaVersion
        self.rules = rules
    }
}

/// Hardened `0600` POSIX JSON persistence for saved global (`All Apps`) and `Per-App` (`bundleID`)
/// custom instructions (`DESIGN.md` §3.3 #2, §5.3, §5.5, §6.5 #4, §8.2 T9).
///
/// - Default path: `~/Library/Application Support/Skydive/custom-instructions.json` (parent `0700`, file `0600`).
/// - Rejects symlinks (`O_NOFOLLOW`, `lstat`/`fstat`), non-regular files, mismatched owner UID, and group/world/exec bits (`(mode & 0o177) != 0`).
/// - Atomic temp-file write (`O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, `fchmod(0600)`, `fsync`, `rename`).
/// - Enforces hard save-time `<= 200`-token enabled budget via `CustomInstructionTokenEstimator`.
/// - Rejects pasted secret/API-key tokens via word-boundary-anchored, length-qualified lexical detectors without echoing secret text.
public actor CustomInstructionStore: CustomInstructionStoring {
    public static let currentSchemaVersion: Int = 1
    public static let maxFileBytes: Int = 262_144 // 256 KiB
    public static let hardTokenCap: Int = CustomInstructionRule.hardTokenBudgetCap // 200

    private static let allowedRootKeys: Set<String> = [
        "schemaVersion",
        "rules"
    ]

    private struct SecretDetectorSpec: Sendable {
        let category: String
        let pattern: String
        let caseInsensitive: Bool
    }

    private static let secretDetectors: [SecretDetectorSpec] = [
        SecretDetectorSpec(
            category: "api_key_sk",
            pattern: #"(?:^|[^A-Za-z0-9])sk-(?:ant-|proj-|live-|test-)?[A-Za-z0-9_-]{20,}"#,
            caseInsensitive: false
        ),
        SecretDetectorSpec(
            category: "google_api_key",
            pattern: #"(?:^|[^A-Za-z0-9])AIza[0-9A-Za-z_-]{31,}"#,
            caseInsensitive: false
        ),
        SecretDetectorSpec(
            category: "github_token",
            pattern: #"(?:^|[^A-Za-z0-9])(?:(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{24,}|github_pat_[A-Za-z0-9_]{24,})"#,
            caseInsensitive: false
        ),
        SecretDetectorSpec(
            category: "slack_token",
            pattern: #"(?:^|[^A-Za-z0-9])xox[baprs]-[0-9A-Za-z-]{20,}"#,
            caseInsensitive: false
        ),
        SecretDetectorSpec(
            category: "bearer_token",
            pattern: #"(?:^|[^A-Za-z0-9])bearer\s+[A-Za-z0-9._~+/=-]{20,}"#,
            caseInsensitive: true
        )
    ]

    public nonisolated let fileURL: URL
    private let configuredHardTokenCap: Int
    private let expectedUIDProvider: @Sendable () -> UInt32
    private let now: @Sendable () -> Date
    private var recordedLoadError: CustomInstructionValidationError?

    public init(
        fileURL: URL? = nil,
        hardTokenCap: Int = CustomInstructionStore.hardTokenCap,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.configuredHardTokenCap = min(max(1, hardTokenCap), CustomInstructionStore.hardTokenCap)
        self.expectedUIDProvider = { Darwin.geteuid() }
        self.now = now
    }

    public init(
        fileURL: URL?,
        hardTokenCap: Int = CustomInstructionStore.hardTokenCap,
        expectedUIDProvider: @escaping @Sendable () -> UInt32,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.configuredHardTokenCap = min(max(1, hardTokenCap), CustomInstructionStore.hardTokenCap)
        self.expectedUIDProvider = expectedUIDProvider
        self.now = now
    }

    public static func defaultFileURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)

        return appSupport
            .appendingPathComponent("Skydive", isDirectory: true)
            .appendingPathComponent("custom-instructions.json", isDirectory: false)
    }

    /// Returns static secret category ID (`"api_key_sk"`, `"google_api_key"`, `"github_token"`, `"slack_token"`, `"bearer_token"`)
    /// iff `text` matches a boundary-anchored, length-qualified credential token; returns `nil` on ordinary prose
    /// (`"task-based"`, `"desk-lamp"`, `"risk-free"`, `"ask-first"`, `"Bearer token"`).
    public static func detectProhibitedSecretCategory(in text: String) -> String? {
        guard !text.isEmpty else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for spec in secretDetectors {
            let options: NSRegularExpression.Options = spec.caseInsensitive ? [.caseInsensitive] : []
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: options) else {
                continue
            }
            if regex.firstMatch(in: text, options: [], range: nsRange) != nil {
                return spec.category
            }
        }
        return nil
    }

    // MARK: - CustomInstructionStoring

    public func loadSnapshot() async -> CustomInstructionStoreSnapshot {
        do {
            let rules = try readValidatedRulesFromDisk()
            recordedLoadError = nil
            return CustomInstructionStoreSnapshot(
                rules: rules,
                loadError: nil,
                hardTokenCap: configuredHardTokenCap,
                loadSucceededCleanly: true
            )
        } catch let validationError as CustomInstructionValidationError {
            recordedLoadError = validationError
            return CustomInstructionStoreSnapshot(
                rules: [],
                loadError: validationError,
                hardTokenCap: configuredHardTokenCap,
                loadSucceededCleanly: false
            )
        } catch {
            let wrapped = CustomInstructionValidationError.storageFailure("Failed to load custom instructions.")
            recordedLoadError = wrapped
            return CustomInstructionStoreSnapshot(
                rules: [],
                loadError: wrapped,
                hardTokenCap: configuredHardTokenCap,
                loadSucceededCleanly: false
            )
        }
    }

    public func loadRules() async throws -> [CustomInstructionRule] {
        do {
            let rules = try readValidatedRulesFromDisk()
            recordedLoadError = nil
            return rules
        } catch let validationError as CustomInstructionValidationError {
            recordedLoadError = validationError
            return []
        } catch {
            let wrapped = CustomInstructionValidationError.storageFailure("Failed to load custom instructions.")
            recordedLoadError = wrapped
            return []
        }
    }

    public func lastLoadError() async -> CustomInstructionValidationError? {
        recordedLoadError
    }

    public func currentBudget() async throws -> CustomInstructionBudgetSnapshot {
        let rules = try await loadRules()
        return CustomInstructionTokenEstimator.evaluateBudget(
            rules: rules,
            hardCapTokens: configuredHardTokenCap
        )
    }

    @discardableResult
    public func createRule(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String,
        isEnabled: Bool
    ) async throws -> CustomInstructionRule {
        let existing = try readRulesForMutation()
        let validated = try CustomInstructionRuleValidator.validateFields(
            scope: scope,
            appDisplayName: appDisplayName,
            instructionText: instructionText
        )
        let timestamp = now()
        let nextSortOrder = (existing.map(\.sortOrder).max() ?? -1) + 1
        let created = CustomInstructionRule(
            id: UUID(),
            scope: validated.scope,
            appDisplayName: validated.appDisplayName,
            instructionText: validated.instructionText,
            isEnabled: isEnabled,
            sortOrder: nextSortOrder,
            createdAt: timestamp,
            updatedAt: timestamp
        )

        var candidateList = existing
        candidateList.append(created)
        try CustomInstructionRuleValidator.validateRuleCollection(
            candidateList,
            hardTokenCap: configuredHardTokenCap
        )

        let sortedList = CustomInstructionRuleValidator.normalizedSortOrders(in: candidateList)
        try writeDocumentAtomically0600(
            PersistedCustomInstructionsDocument(
                schemaVersion: Self.currentSchemaVersion,
                rules: sortedList
            )
        )
        recordedLoadError = nil
        return sortedList.first { $0.id == created.id } ?? created
    }

    @discardableResult
    public func updateRule(_ updated: CustomInstructionRule) async throws -> CustomInstructionRule {
        var existing = try readRulesForMutation()
        guard let targetIndex = existing.firstIndex(where: { $0.id == updated.id }) else {
            throw CustomInstructionValidationError.ruleNotFound(updated.id)
        }

        let validated = try CustomInstructionRuleValidator.validateFields(
            scope: updated.scope,
            appDisplayName: updated.appDisplayName,
            instructionText: updated.instructionText
        )
        var modified = updated
        modified.scope = validated.scope
        modified.appDisplayName = validated.appDisplayName
        modified.instructionText = validated.instructionText
        modified.createdAt = existing[targetIndex].createdAt
        modified.updatedAt = now()

        existing[targetIndex] = modified
        try CustomInstructionRuleValidator.validateRuleCollection(
            existing,
            hardTokenCap: configuredHardTokenCap
        )

        let sortedList = CustomInstructionRuleValidator.normalizedSortOrders(in: existing)
        try writeDocumentAtomically0600(
            PersistedCustomInstructionsDocument(
                schemaVersion: Self.currentSchemaVersion,
                rules: sortedList
            )
        )
        recordedLoadError = nil
        return sortedList.first { $0.id == modified.id } ?? modified
    }

    public func deleteRule(id: UUID) async throws {
        var existing = try readRulesForMutation()
        guard let index = existing.firstIndex(where: { $0.id == id }) else {
            throw CustomInstructionValidationError.ruleNotFound(id)
        }
        existing.remove(at: index)
        let sortedList = CustomInstructionRuleValidator.normalizedSortOrders(in: existing)
        try writeDocumentAtomically0600(
            PersistedCustomInstructionsDocument(
                schemaVersion: Self.currentSchemaVersion,
                rules: sortedList
            )
        )
        recordedLoadError = nil
    }

    public func reorderRules(orderedIDs: [UUID]) async throws -> [CustomInstructionRule] {
        let existing = try readRulesForMutation()
        let reordered = try CustomInstructionRuleValidator.applyReorder(
            existing: existing,
            orderedIDs: orderedIDs,
            updatedAt: now()
        )
        try CustomInstructionRuleValidator.validateRuleCollection(
            reordered,
            hardTokenCap: configuredHardTokenCap
        )
        try writeDocumentAtomically0600(
            PersistedCustomInstructionsDocument(
                schemaVersion: Self.currentSchemaVersion,
                rules: reordered
            )
        )
        recordedLoadError = nil
        return reordered
    }

    @discardableResult
    public func setRuleEnabled(id: UUID, isEnabled: Bool) async throws -> CustomInstructionRule {
        var existing = try readRulesForMutation()
        guard let index = existing.firstIndex(where: { $0.id == id }) else {
            throw CustomInstructionValidationError.ruleNotFound(id)
        }

        existing[index].isEnabled = isEnabled
        existing[index].updatedAt = now()

        if isEnabled {
            try CustomInstructionRuleValidator.validateRuleCollection(
                existing,
                hardTokenCap: configuredHardTokenCap
            )
        }

        let sortedList = CustomInstructionRuleValidator.normalizedSortOrders(in: existing)
        try writeDocumentAtomically0600(
            PersistedCustomInstructionsDocument(
                schemaVersion: Self.currentSchemaVersion,
                rules: sortedList
            )
        )
        recordedLoadError = nil
        return sortedList.first { $0.id == id } ?? existing[index]
    }

    public func resolveActivePromptRules(
        frontmostBundleID: String?,
        targetBundleIDsInUtterance: Set<String>
    ) async throws -> [CustomInstructionRule] {
        let rules = try await loadRules()
        return CustomInstructionRuleValidator.resolveActiveRules(
            from: rules,
            frontmostBundleID: frontmostBundleID,
            targetBundleIDsInUtterance: targetBundleIDsInUtterance
        )
    }

    // MARK: - Hardened POSIX Read & Atomic 0600 Write

    private func readRulesForMutation() throws -> [CustomInstructionRule] {
        do {
            return try readValidatedRulesFromDisk()
        } catch let validationError as CustomInstructionValidationError {
            recordedLoadError = validationError
            throw validationError
        } catch {
            let wrapped = CustomInstructionValidationError.storageFailure("Failed to read custom instructions store.")
            recordedLoadError = wrapped
            throw wrapped
        }
    }

    private func readValidatedRulesFromDisk() throws -> [CustomInstructionRule] {
        try Self.validateTargetFileURL(fileURL)
        let path = fileURL.path
        let expectedUID = expectedUIDProvider()

        var st = Darwin.stat()
        if Darwin.lstat(path, &st) != 0 {
            let err = Darwin.errno
            if err == ENOENT {
                return []
            }
            throw CustomInstructionValidationError.storageFailure("lstat failed (errno \(err)).")
        }

        try Self.verifySafeRegularFileStat(st, path: path, expectedUID: expectedUID)

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = Darwin.errno
            if err == ELOOP {
                throw CustomInstructionValidationError.storageFailure("Refusing symbolic link at custom instructions path.")
            }
            throw CustomInstructionValidationError.storageFailure("open failed (errno \(err)).")
        }
        defer {
            _ = Darwin.close(fd)
        }

        var openedStat = Darwin.stat()
        guard Darwin.fstat(fd, &openedStat) == 0 else {
            throw CustomInstructionValidationError.storageFailure("fstat failed (errno \(Darwin.errno)).")
        }
        try Self.verifySafeRegularFileStat(openedStat, path: path, expectedUID: expectedUID)

        let data = try Self.readAllBytes(fromFD: fd, maxBytes: Self.maxFileBytes)
        let decoded = try Self.decodeAndValidateDocument(data, hardTokenCap: configuredHardTokenCap)
        return CustomInstructionRuleValidator.sortCanonically(decoded.rules)
    }

    private func writeDocumentAtomically0600(_ document: PersistedCustomInstructionsDocument) throws {
        try Self.validateTargetFileURL(fileURL)
        try CustomInstructionRuleValidator.validateRuleCollection(
            document.rules,
            hardTokenCap: configuredHardTokenCap
        )

        let destPath = fileURL.path
        let parentURL = fileURL.deletingLastPathComponent()
        let parentPath = parentURL.path
        let expectedUID = expectedUIDProvider()

        var existingStat = Darwin.stat()
        if Darwin.lstat(destPath, &existingStat) == 0 {
            let fileType = existingStat.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw CustomInstructionValidationError.storageFailure("Refusing symbolic link at custom instructions path.")
            }
            if fileType != S_IFREG {
                throw CustomInstructionValidationError.storageFailure("Custom instructions path is not a regular file.")
            }
            if existingStat.st_uid != expectedUID {
                throw CustomInstructionValidationError.storageFailure(
                    "Custom instructions file owner UID \(existingStat.st_uid) does not match expected UID \(expectedUID)."
                )
            }
        } else if Darwin.errno != ENOENT {
            throw CustomInstructionValidationError.storageFailure(
                "lstat failed on destination (errno \(Darwin.errno))."
            )
        }

        try ensureParentDirectoryExists0700(parentURL: parentURL, parentPath: parentPath)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encodedData: Data
        do {
            encodedData = try encoder.encode(document)
        } catch {
            throw CustomInstructionValidationError.storageFailure("Failed to encode custom instructions JSON.")
        }

        guard encodedData.count <= Self.maxFileBytes else {
            throw CustomInstructionValidationError.storageFailure(
                "Encoded custom instructions exceed \(Self.maxFileBytes) bytes."
            )
        }

        let tempFileURL = parentURL.appendingPathComponent(
            ".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)",
            isDirectory: false
        )
        let tempPath = tempFileURL.path

        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw CustomInstructionValidationError.storageFailure(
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

        var tempStat = Darwin.stat()
        guard Darwin.fstat(fd, &tempStat) == 0 else {
            throw CustomInstructionValidationError.storageFailure("fstat on temporary file failed (errno \(Darwin.errno)).")
        }
        guard (tempStat.st_mode & S_IFMT) == S_IFREG, tempStat.st_uid == expectedUID else {
            throw CustomInstructionValidationError.storageFailure("Temporary file failed regular-file or owner UID check.")
        }

        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw CustomInstructionValidationError.storageFailure("fchmod(0600) failed (errno \(Darwin.errno)).")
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
                    throw CustomInstructionValidationError.storageFailure("write failed (errno \(Darwin.errno)).")
                }
                offset += written
                bytesRemaining -= written
            }
        }

        guard Darwin.fsync(fd) == 0 else {
            throw CustomInstructionValidationError.storageFailure("fsync failed (errno \(Darwin.errno)).")
        }

        tempClosed = true
        guard Darwin.close(fd) == 0 else {
            throw CustomInstructionValidationError.storageFailure("close failed (errno \(Darwin.errno)).")
        }

        var preRenameStat = Darwin.stat()
        if Darwin.lstat(destPath, &preRenameStat) == 0 {
            let destType = preRenameStat.st_mode & S_IFMT
            if destType == S_IFLNK {
                throw CustomInstructionValidationError.storageFailure("Refusing symbolic link at custom instructions path.")
            }
            if destType != S_IFREG {
                throw CustomInstructionValidationError.storageFailure("Custom instructions path is not a regular file.")
            }
            if preRenameStat.st_uid != expectedUID {
                throw CustomInstructionValidationError.storageFailure(
                    "Custom instructions file owner UID \(preRenameStat.st_uid) does not match expected UID \(expectedUID)."
                )
            }
        }

        guard Darwin.rename(tempPath, destPath) == 0 else {
            throw CustomInstructionValidationError.storageFailure("rename failed (errno \(Darwin.errno)).")
        }
        tempRenamed = true
    }

    private func ensureParentDirectoryExists0700(parentURL: URL, parentPath: String) throws {
        var parentStat = Darwin.stat()
        if Darwin.lstat(parentPath, &parentStat) == 0 {
            let parentType = parentStat.st_mode & S_IFMT
            if parentType == S_IFLNK && parentPath != "/tmp" && parentPath != "/var" {
                throw CustomInstructionValidationError.storageFailure("Refusing symbolic link parent directory.")
            }
            if parentType != S_IFDIR && parentType != S_IFLNK {
                throw CustomInstructionValidationError.storageFailure("Parent path is not a directory.")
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
            throw CustomInstructionValidationError.storageFailure("Failed to create parent directory.")
        }
    }

    private static func validateTargetFileURL(_ url: URL) throws {
        guard url.isFileURL else {
            throw CustomInstructionValidationError.storageFailure("Custom instructions URL must use file:// scheme.")
        }
        if url.hasDirectoryPath {
            throw CustomInstructionValidationError.storageFailure("Custom instructions URL must reference a file, not a directory.")
        }
        let components = url.pathComponents
        guard !components.isEmpty, components != ["/"] else {
            throw CustomInstructionValidationError.storageFailure("Custom instructions path must not be empty or '/'.")
        }
        if components.contains("..") {
            throw CustomInstructionValidationError.storageFailure("Parent path traversal ('..') is prohibited.")
        }
        let fileName = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else {
            throw CustomInstructionValidationError.storageFailure("Invalid custom instructions filename.")
        }
        let parentPath = url.deletingLastPathComponent().path
        guard !parentPath.isEmpty else {
            throw CustomInstructionValidationError.storageFailure("Missing parent directory path.")
        }

        if parentPath != "/tmp" && parentPath != "/var" {
            var parentStat = Darwin.stat()
            if Darwin.lstat(parentPath, &parentStat) == 0 {
                let parentType = parentStat.st_mode & S_IFMT
                if parentType == S_IFLNK {
                    throw CustomInstructionValidationError.storageFailure("Refusing symbolic link parent directory.")
                }
                if parentType != S_IFDIR {
                    throw CustomInstructionValidationError.storageFailure("Parent path exists and is not a directory.")
                }
            }
        }
    }

    private static func verifySafeRegularFileStat(
        _ st: Darwin.stat,
        path: String,
        expectedUID: UInt32
    ) throws {
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw CustomInstructionValidationError.storageFailure("Refusing symbolic link at custom instructions path.")
        }
        guard fileType == S_IFREG else {
            throw CustomInstructionValidationError.storageFailure("Custom instructions path is not a regular file.")
        }
        guard st.st_uid == expectedUID else {
            throw CustomInstructionValidationError.storageFailure(
                "Custom instructions file owner UID \(st.st_uid) does not match expected UID \(expectedUID)."
            )
        }
        let posixPermissions = UInt16(st.st_mode & 0o777)
        if (posixPermissions & 0o177) != 0 {
            throw CustomInstructionValidationError.storageFailure(
                String(format: "Custom instructions file has unsafe POSIX mode 0%03o (expected 0600).", posixPermissions)
            )
        }
        if st.st_size < 0 || Int(st.st_size) > maxFileBytes {
            throw CustomInstructionValidationError.storageFailure(
                "Custom instructions file exceeds maximum file size (\(maxFileBytes) bytes)."
            )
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
                throw CustomInstructionValidationError.storageFailure("read failed (errno \(Darwin.errno)).")
            }
            if bytesRead == 0 {
                break
            }
            if buffer.count + bytesRead > maxBytes {
                throw CustomInstructionValidationError.storageFailure(
                    "Custom instructions file exceeds maximum file size (\(maxBytes) bytes)."
                )
            }
            buffer.append(contentsOf: chunk[0..<bytesRead])
        }

        return buffer
    }

    private static func decodeAndValidateDocument(
        _ data: Data,
        hardTokenCap: Int
    ) throws -> PersistedCustomInstructionsDocument {
        guard !data.isEmpty else {
            throw CustomInstructionValidationError.storageFailure("Custom instructions JSON file is empty.")
        }

        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw CustomInstructionValidationError.storageFailure("Corrupt custom instructions JSON.")
        }

        guard let rootDict = rawObject as? [String: Any] else {
            throw CustomInstructionValidationError.storageFailure("Custom instructions root JSON must be an object.")
        }

        for key in rootDict.keys where !allowedRootKeys.contains(key) {
            throw CustomInstructionValidationError.storageFailure("Unexpected root key '\(key)' in custom instructions JSON.")
        }

        if let rawVersion = rootDict["schemaVersion"] as? Int, rawVersion != currentSchemaVersion {
            throw CustomInstructionValidationError.storageFailure(
                "Unsupported custom instructions schemaVersion \(rawVersion)."
            )
        }

        let decoded: PersistedCustomInstructionsDocument
        do {
            decoded = try JSONDecoder().decode(PersistedCustomInstructionsDocument.self, from: data)
        } catch {
            throw CustomInstructionValidationError.storageFailure("Corrupt custom instructions schema payload.")
        }

        guard decoded.schemaVersion == currentSchemaVersion else {
            throw CustomInstructionValidationError.storageFailure(
                "Unsupported custom instructions schemaVersion \(decoded.schemaVersion)."
            )
        }

        try CustomInstructionRuleValidator.validateRuleCollection(
            decoded.rules,
            hardTokenCap: hardTokenCap
        )
        return decoded
    }
}

// MARK: - In-Memory Isolated Store Fallback (Zero Host-Disk Side Effects in Uninjected Unit Tests)

public actor InMemoryCustomInstructionStore: CustomInstructionStoring {
    private var rules: [CustomInstructionRule]
    private let configuredHardTokenCap: Int
    private let now: @Sendable () -> Date

    public init(
        initialRules: [CustomInstructionRule] = [],
        hardTokenCap: Int = CustomInstructionStore.hardTokenCap,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.rules = CustomInstructionRuleValidator.sortCanonically(initialRules)
        self.configuredHardTokenCap = min(max(1, hardTokenCap), CustomInstructionStore.hardTokenCap)
        self.now = now
    }

    public func loadSnapshot() async -> CustomInstructionStoreSnapshot {
        CustomInstructionStoreSnapshot(
            rules: CustomInstructionRuleValidator.sortCanonically(rules),
            loadError: nil,
            hardTokenCap: configuredHardTokenCap,
            loadSucceededCleanly: true
        )
    }

    public func loadRules() async throws -> [CustomInstructionRule] {
        CustomInstructionRuleValidator.sortCanonically(rules)
    }

    public func lastLoadError() async -> CustomInstructionValidationError? {
        nil
    }

    public func currentBudget() async throws -> CustomInstructionBudgetSnapshot {
        CustomInstructionTokenEstimator.evaluateBudget(
            rules: rules,
            hardCapTokens: configuredHardTokenCap
        )
    }

    @discardableResult
    public func createRule(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String,
        isEnabled: Bool
    ) async throws -> CustomInstructionRule {
        let validated = try CustomInstructionRuleValidator.validateFields(
            scope: scope,
            appDisplayName: appDisplayName,
            instructionText: instructionText
        )
        let timestamp = now()
        let nextSortOrder = (rules.map(\.sortOrder).max() ?? -1) + 1
        let created = CustomInstructionRule(
            id: UUID(),
            scope: validated.scope,
            appDisplayName: validated.appDisplayName,
            instructionText: validated.instructionText,
            isEnabled: isEnabled,
            sortOrder: nextSortOrder,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        var candidate = rules
        candidate.append(created)
        try CustomInstructionRuleValidator.validateRuleCollection(candidate, hardTokenCap: configuredHardTokenCap)
        rules = CustomInstructionRuleValidator.normalizedSortOrders(in: candidate)
        return rules.first { $0.id == created.id } ?? created
    }

    @discardableResult
    public func updateRule(_ updated: CustomInstructionRule) async throws -> CustomInstructionRule {
        guard let index = rules.firstIndex(where: { $0.id == updated.id }) else {
            throw CustomInstructionValidationError.ruleNotFound(updated.id)
        }
        let validated = try CustomInstructionRuleValidator.validateFields(
            scope: updated.scope,
            appDisplayName: updated.appDisplayName,
            instructionText: updated.instructionText
        )
        var candidate = rules
        var modified = updated
        modified.scope = validated.scope
        modified.appDisplayName = validated.appDisplayName
        modified.instructionText = validated.instructionText
        modified.createdAt = rules[index].createdAt
        modified.updatedAt = now()
        candidate[index] = modified
        try CustomInstructionRuleValidator.validateRuleCollection(candidate, hardTokenCap: configuredHardTokenCap)
        rules = CustomInstructionRuleValidator.normalizedSortOrders(in: candidate)
        return rules.first { $0.id == modified.id } ?? modified
    }

    public func deleteRule(id: UUID) async throws {
        guard let index = rules.firstIndex(where: { $0.id == id }) else {
            throw CustomInstructionValidationError.ruleNotFound(id)
        }
        var candidate = rules
        candidate.remove(at: index)
        rules = CustomInstructionRuleValidator.normalizedSortOrders(in: candidate)
    }

    public func reorderRules(orderedIDs: [UUID]) async throws -> [CustomInstructionRule] {
        let reordered = try CustomInstructionRuleValidator.applyReorder(
            existing: rules,
            orderedIDs: orderedIDs,
            updatedAt: now()
        )
        try CustomInstructionRuleValidator.validateRuleCollection(reordered, hardTokenCap: configuredHardTokenCap)
        rules = reordered
        return reordered
    }

    @discardableResult
    public func setRuleEnabled(id: UUID, isEnabled: Bool) async throws -> CustomInstructionRule {
        guard let index = rules.firstIndex(where: { $0.id == id }) else {
            throw CustomInstructionValidationError.ruleNotFound(id)
        }
        var candidate = rules
        candidate[index].isEnabled = isEnabled
        candidate[index].updatedAt = now()
        if isEnabled {
            try CustomInstructionRuleValidator.validateRuleCollection(candidate, hardTokenCap: configuredHardTokenCap)
        }
        rules = CustomInstructionRuleValidator.normalizedSortOrders(in: candidate)
        return rules.first { $0.id == id } ?? candidate[index]
    }

    public func resolveActivePromptRules(
        frontmostBundleID: String?,
        targetBundleIDsInUtterance: Set<String>
    ) async throws -> [CustomInstructionRule] {
        CustomInstructionRuleValidator.resolveActiveRules(
            from: rules,
            frontmostBundleID: frontmostBundleID,
            targetBundleIDsInUtterance: targetBundleIDsInUtterance
        )
    }
}

// MARK: - Shared Pure Rule Validation, Ordering & Scope Resolution

enum CustomInstructionRuleValidator {
    struct ValidatedRuleFields: Sendable {
        let scope: CustomInstructionScope
        let appDisplayName: String?
        let instructionText: String
    }

    static func validateFields(
        scope: CustomInstructionScope,
        appDisplayName: String?,
        instructionText: String
    ) throws -> ValidatedRuleFields {
        let rawUTF8Count = instructionText.utf8.count
        if rawUTF8Count > CustomInstructionRule.maxInstructionUTF8Bytes {
            throw CustomInstructionValidationError.oversizedInstructionPayload(
                utf8ByteCount: rawUTF8Count,
                maxUTF8Bytes: CustomInstructionRule.maxInstructionUTF8Bytes
            )
        }

        if let secretCategory = CustomInstructionStore.detectProhibitedSecretCategory(in: instructionText) {
            throw CustomInstructionValidationError.prohibitedSecretLiteralDetected(category: secretCategory)
        }

        if let appDisplayName,
           let secretCategory = CustomInstructionStore.detectProhibitedSecretCategory(in: appDisplayName) {
            throw CustomInstructionValidationError.prohibitedSecretLiteralDetected(category: secretCategory)
        }

        let singleLineInstruction = collapseToSingleLine(instructionText)
        guard !singleLineInstruction.isEmpty else {
            throw CustomInstructionValidationError.emptyInstructionText
        }

        let normalizedScope: CustomInstructionScope
        switch scope {
        case .allApps:
            normalizedScope = .allApps
        case .perApp(let rawBundleID):
            if let secretCategory = CustomInstructionStore.detectProhibitedSecretCategory(in: rawBundleID) {
                throw CustomInstructionValidationError.prohibitedSecretLiteralDetected(category: secretCategory)
            }
            let trimmedBundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidBundleIdentifier(trimmedBundleID) else {
                throw CustomInstructionValidationError.invalidBundleIdentifier(rawBundleID)
            }
            normalizedScope = .perApp(bundleIdentifier: trimmedBundleID)
        }

        let normalizedDisplayName: String?
        if let appDisplayName {
            let collapsedName = collapseToSingleLine(appDisplayName)
            normalizedDisplayName = collapsedName.isEmpty ? nil : collapsedName
        } else {
            normalizedDisplayName = nil
        }

        return ValidatedRuleFields(
            scope: normalizedScope,
            appDisplayName: normalizedDisplayName,
            instructionText: singleLineInstruction
        )
    }

    static func validateRuleCollection(
        _ rules: [CustomInstructionRule],
        hardTokenCap: Int
    ) throws {
        var seenIDs: Set<UUID> = []
        seenIDs.reserveCapacity(rules.count)

        for rule in rules {
            if !seenIDs.insert(rule.id).inserted {
                throw CustomInstructionValidationError.duplicateRuleID(rule.id)
            }
            _ = try validateFields(
                scope: rule.scope,
                appDisplayName: rule.appDisplayName,
                instructionText: rule.instructionText
            )
        }

        let budget = CustomInstructionTokenEstimator.evaluateBudget(
            rules: rules,
            hardCapTokens: hardTokenCap
        )
        if budget.enabledTotalTokens > budget.hardCapTokens {
            throw CustomInstructionValidationError.tokenBudgetExceeded(
                projectedTokens: budget.enabledTotalTokens,
                capTokens: budget.hardCapTokens
            )
        }
    }

    static func applyReorder(
        existing: [CustomInstructionRule],
        orderedIDs: [UUID],
        updatedAt: Date
    ) throws -> [CustomInstructionRule] {
        var seenOrdered: Set<UUID> = []
        seenOrdered.reserveCapacity(orderedIDs.count)
        for id in orderedIDs {
            if !seenOrdered.insert(id).inserted {
                throw CustomInstructionValidationError.duplicateRuleID(id)
            }
        }

        let canonicalExisting = sortCanonically(existing)
        var byID: [UUID: CustomInstructionRule] = [:]
        byID.reserveCapacity(canonicalExisting.count)
        for rule in canonicalExisting {
            byID[rule.id] = rule
        }

        var result: [CustomInstructionRule] = []
        result.reserveCapacity(canonicalExisting.count)

        for id in orderedIDs {
            guard let matched = byID[id] else {
                throw CustomInstructionValidationError.ruleNotFound(id)
            }
            result.append(matched)
        }

        for rule in canonicalExisting where !seenOrdered.contains(rule.id) {
            result.append(rule)
        }

        for index in result.indices {
            if result[index].sortOrder != index {
                result[index].sortOrder = index
                result[index].updatedAt = updatedAt
            }
        }
        return result
    }

    static func sortCanonically(_ rules: [CustomInstructionRule]) -> [CustomInstructionRule] {
        rules.sorted(by: canonicalOrder)
    }

    static func normalizedSortOrders(in rules: [CustomInstructionRule]) -> [CustomInstructionRule] {
        var sorted = sortCanonically(rules)
        for index in sorted.indices {
            sorted[index].sortOrder = index
        }
        return sorted
    }

    static func resolveActiveRules(
        from rules: [CustomInstructionRule],
        frontmostBundleID: String?,
        targetBundleIDsInUtterance: Set<String>
    ) -> [CustomInstructionRule] {
        let sorted = sortCanonically(rules)
        let globalEnabled = sorted.filter { $0.isEnabled && $0.scope.isAllApps }

        var activeBundles: Set<String> = []
        if let frontmostBundleID {
            let normalizedFrontmost = frontmostBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedFrontmost.isEmpty {
                activeBundles.insert(normalizedFrontmost)
            }
        }
        for rawTargetBundle in targetBundleIDsInUtterance {
            let normalizedTarget = rawTargetBundle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedTarget.isEmpty {
                activeBundles.insert(normalizedTarget)
            }
        }

        let perAppEnabled = sorted.filter { rule in
            guard rule.isEnabled, let ruleBundleID = rule.scope.bundleIdentifier else {
                return false
            }
            let normalizedRuleBundle = ruleBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !normalizedRuleBundle.isEmpty && activeBundles.contains(normalizedRuleBundle)
        }

        return globalEnabled + perAppEnabled
    }

    private static func canonicalOrder(_ lhs: CustomInstructionRule, _ rhs: CustomInstructionRule) -> Bool {
        if lhs.sortOrder != rhs.sortOrder {
            return lhs.sortOrder < rhs.sortOrder
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func collapseToSingleLine(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func isValidBundleIdentifier(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty,
              bundleID.utf8.count <= 255,
              !bundleID.hasPrefix("."),
              !bundleID.hasSuffix(".") else {
            return false
        }
        let segments = bundleID.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else {
            return false
        }
        for segment in segments {
            guard !segment.isEmpty else {
                return false
            }
            for scalar in segment.unicodeScalars {
                let isAllowedASCII = scalar.isASCII
                    && ((scalar.value >= 0x30 && scalar.value <= 0x39)
                        || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                        || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                        || scalar == "-"
                        || scalar == "_")
                if !isAllowedASCII {
                    return false
                }
            }
        }
        return true
    }
}
