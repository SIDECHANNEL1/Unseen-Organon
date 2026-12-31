import Darwin
import Foundation
import os

public enum ScratchWorkspaceError: Error, LocalizedError, Sendable, Equatable {
    case invalidBaseDirectory(reason: String)
    case creationFailed(reason: String, errnoCode: Int32?)
    case notRegularDirectory(reason: String)
    case insecurePermissions(actualOctal: UInt16)
    case invalidRelativePath(String)
    case workspaceAlreadyCleanedUp
    case cleanupRefusedUnsafeTarget(reason: String)
    case cleanupFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseDirectory(let reason):
            return "Invalid scratch base directory: \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .creationFailed(let reason, let errnoCode):
            let codeSuffix = errnoCode.map { " (errno \($0))" } ?? ""
            return "Failed to create scratch workspace: \(ScratchWorkspace.sanitizeArtifactString(reason))\(codeSuffix)"
        case .notRegularDirectory(let reason):
            return "Scratch workspace path is not a regular directory: \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .insecurePermissions(let actualOctal):
            return String(format: "Scratch workspace permissions must be 0700, got %04o", actualOctal)
        case .invalidRelativePath(let path):
            return "Invalid scratch-relative path: \(ScratchWorkspace.sanitizeArtifactString(path))"
        case .workspaceAlreadyCleanedUp:
            return "Scratch workspace has already been cleaned up"
        case .cleanupRefusedUnsafeTarget(let reason):
            return "Refused unsafe scratch cleanup target: \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .cleanupFailed(let reason):
            return "Failed to clean up scratch workspace: \(ScratchWorkspace.sanitizeArtifactString(reason))"
        }
    }
}

/// Ephemeral per-trial `0700` scratch directory (`skydive-eval-<UUID>`) provisioner
/// with symlink-safe cleanup and host home-path sanitization for evaluation artifacts.
public final class ScratchWorkspace: Sendable {
    public static let directoryPrefix = "skydive-eval-"
    public static let artifactScratchPlaceholder = "<scratch>"
    public static let redactedHomePlaceholder = "<redacted-home>"

    public let trialID: UUID
    public let directoryName: String
    public let rootURL: URL

    private let cleanedUpLock: OSAllocatedUnfairLock<Bool>

    public var isCleanedUp: Bool {
        cleanedUpLock.withLock { $0 }
    }

    public init(
        trialID: UUID = UUID(),
        baseDirectoryURL: URL? = nil
    ) throws {
        let resolvedBase = try Self.resolveValidatedBaseDirectory(customBaseURL: baseDirectoryURL)
        let name = "\(Self.directoryPrefix)\(trialID.uuidString.lowercased())"
        let candidateURL = resolvedBase
            .appendingPathComponent(name, isDirectory: true)
            .standardizedFileURL

        try Self.ensureBaseDirectoryExists(resolvedBase)
        try Self.createStrict0700Directory(atPath: candidateURL.path)

        self.trialID = trialID
        self.directoryName = name
        self.rootURL = candidateURL
        self.cleanedUpLock = OSAllocatedUnfairLock(initialState: false)
    }

    public static func withWorkspace<T>(
        trialID: UUID = UUID(),
        baseDirectoryURL: URL? = nil,
        _ operation: (ScratchWorkspace) throws -> T
    ) throws -> T {
        let workspace = try ScratchWorkspace(trialID: trialID, baseDirectoryURL: baseDirectoryURL)
        defer {
            try? workspace.cleanup()
        }
        return try operation(workspace)
    }

    public static func withWorkspace<T>(
        trialID: UUID = UUID(),
        baseDirectoryURL: URL? = nil,
        _ operation: (ScratchWorkspace) async throws -> T
    ) async throws -> T {
        let workspace = try ScratchWorkspace(trialID: trialID, baseDirectoryURL: baseDirectoryURL)
        defer {
            try? workspace.cleanup()
        }
        return try await operation(workspace)
    }

    /// Resolves a relative file path inside `<scratch>` while rejecting absolute paths and `..` traversal.
    public func fileURL(_ relativePath: String) throws -> URL {
        guard !isCleanedUp else {
            throw ScratchWorkspaceError.workspaceAlreadyCleanedUp
        }
        let components = try Self.validatedRelativeComponents(from: relativePath)
        var result = rootURL
        for (index, component) in components.enumerated() {
            let isLast = (index == components.count - 1)
            result.appendPathComponent(component, isDirectory: !isLast)
        }
        let standardized = result.standardizedFileURL
        guard Self.isSubpath(standardized.path, insideRoot: rootURL.path) else {
            throw ScratchWorkspaceError.invalidRelativePath(relativePath)
        }
        return standardized
    }

    /// Creates a `0700` subdirectory inside `<scratch>` and returns its URL.
    @discardableResult
    public func makeSubdirectory(_ relativePath: String) throws -> URL {
        guard !isCleanedUp else {
            throw ScratchWorkspaceError.workspaceAlreadyCleanedUp
        }
        let components = try Self.validatedRelativeComponents(from: relativePath)
        var current = rootURL
        for component in components {
            current = current.appendingPathComponent(component, isDirectory: true).standardizedFileURL
            guard Self.isSubpath(current.path, insideRoot: rootURL.path) else {
                throw ScratchWorkspaceError.invalidRelativePath(relativePath)
            }
            var st = Darwin.stat()
            if Darwin.lstat(current.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else {
                    throw ScratchWorkspaceError.notRegularDirectory(reason: component)
                }
                if Darwin.chmod(current.path, mode_t(0o700)) != 0 {
                    throw ScratchWorkspaceError.creationFailed(
                        reason: "chmod 0700 failed for subdirectory",
                        errnoCode: Darwin.errno
                    )
                }
            } else if Darwin.errno == ENOENT {
                try Self.createStrict0700Directory(atPath: current.path)
            } else {
                throw ScratchWorkspaceError.creationFailed(
                    reason: "lstat failed for subdirectory",
                    errnoCode: Darwin.errno
                )
            }
        }
        return current
    }

    /// Formats a URL for evaluation logs/artifacts without exposing host home or system temporary paths.
    public func artifactPath(for url: URL) -> String {
        let candidateCanonical = Self.canonicalPath(url.standardizedFileURL.path)
        let rootCanonical = Self.canonicalPath(rootURL.path)

        if candidateCanonical == rootCanonical {
            return Self.artifactScratchPlaceholder
        }
        let rootPrefix = rootCanonical.hasSuffix("/") ? rootCanonical : "\(rootCanonical)/"
        if candidateCanonical.hasPrefix(rootPrefix) {
            let suffix = String(candidateCanonical.dropFirst(rootPrefix.count))
            return "\(Self.artifactScratchPlaceholder)/\(suffix)"
        }
        return Self.sanitizeArtifactString(url.standardizedFileURL.path, scratchRootURL: rootURL)
    }

    /// Scrubs workspace roots and host home directory paths from any string written into artifacts.
    public static func sanitizeArtifactString(_ text: String, scratchRootURL: URL? = nil) -> String {
        var output = text

        if let scratchRootURL {
            let rawRoot = scratchRootURL.standardizedFileURL.path
            let canonicalRoot = canonicalPath(rawRoot)
            for variant in orderedUniqueNonEmpty([canonicalRoot, rawRoot]) {
                output = output.replacingOccurrences(of: variant, with: artifactScratchPlaceholder)
            }
        }

        for homeVariant in detectedHomePathVariants() {
            output = output.replacingOccurrences(of: homeVariant, with: redactedHomePlaceholder)
        }

        // Scrub any remaining `/Users/<account>` or `/private/Users/<account>` segments on macOS.
        output = scrubMacOSUsersSegments(in: output)
        return output
    }

    /// Returns `true` if `text` contains any unredacted host home directory reference.
    public static func containsHostHomePath(_ text: String) -> Bool {
        for homeVariant in detectedHomePathVariants() where text.contains(homeVariant) {
            return true
        }
        if scrubMacOSUsersSegments(in: text) != text {
            return true
        }
        return false
    }

    /// Safely deletes the scratch workspace without following symbolic links. Idempotent.
    public func cleanup() throws {
        let rootPath = rootURL.standardizedFileURL.path
        let lastComponent = rootURL.lastPathComponent

        guard lastComponent == directoryName,
              lastComponent.hasPrefix(Self.directoryPrefix),
              rootPath != "/",
              !Self.detectedHomePathVariants().contains(Self.canonicalPath(rootPath)) else {
            throw ScratchWorkspaceError.cleanupRefusedUnsafeTarget(reason: lastComponent)
        }

        var st = Darwin.stat()
        if Darwin.lstat(rootPath, &st) != 0 {
            let err = Darwin.errno
            if err == ENOENT {
                cleanedUpLock.withLock { $0 = true }
                return
            }
            throw ScratchWorkspaceError.cleanupFailed(reason: "lstat failed (errno \(err))")
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            if Darwin.unlink(rootPath) != 0 && Darwin.errno != ENOENT {
                throw ScratchWorkspaceError.cleanupFailed(reason: "unlink symlink failed (errno \(Darwin.errno))")
            }
            cleanedUpLock.withLock { $0 = true }
            return
        }

        guard fileType == S_IFDIR else {
            throw ScratchWorkspaceError.cleanupRefusedUnsafeTarget(reason: "root is not a directory")
        }

        try Self.removeDirectoryTreeNoFollow(atPath: rootPath)
        cleanedUpLock.withLock { $0 = true }
    }

    // MARK: - Private Helpers

    private static func resolveValidatedBaseDirectory(customBaseURL: URL?) throws -> URL {
        let homeVariants = detectedHomePathVariants()
        let forbiddenSharedHomeTmp = homeVariants.map { "\($0)/tmp" }

        if let customBaseURL {
            guard customBaseURL.isFileURL else {
                throw ScratchWorkspaceError.invalidBaseDirectory(reason: "Base URL must be a file URL")
            }
            let standardized = customBaseURL.standardizedFileURL
            let canonical = canonicalPath(standardized.path)
            if canonical == "/" || homeVariants.contains(canonical) || forbiddenSharedHomeTmp.contains(canonical) {
                throw ScratchWorkspaceError.invalidBaseDirectory(
                    reason: "Refusing root, home root, or shared ~/tmp as scratch base"
                )
            }
            for sharedTmp in forbiddenSharedHomeTmp where canonical.hasPrefix("\(sharedTmp)/") {
                throw ScratchWorkspaceError.invalidBaseDirectory(
                    reason: "Refusing shared ~/tmp subtree as scratch base"
                )
            }
            return standardized
        }

        let systemTemp = FileManager.default.temporaryDirectory.standardizedFileURL
        let canonicalTemp = canonicalPath(systemTemp.path)
        let liesUnderHome = homeVariants.contains { home in
            canonicalTemp == home || canonicalTemp.hasPrefix("\(home)/")
        }

        if liesUnderHome {
            return URL(fileURLWithPath: "/private/tmp", isDirectory: true).standardizedFileURL
        }
        return systemTemp
    }

    private static func ensureBaseDirectoryExists(_ baseURL: URL) throws {
        var st = Darwin.stat()
        if Darwin.lstat(baseURL.path, &st) == 0 {
            let modeType = st.st_mode & S_IFMT
            if modeType == S_IFDIR {
                return
            }
            if modeType == S_IFLNK {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: baseURL.path, isDirectory: &isDirectory),
                   isDirectory.boolValue {
                    return
                }
            }
            throw ScratchWorkspaceError.invalidBaseDirectory(reason: "Base path exists and is not a directory")
        }

        do {
            try FileManager.default.createDirectory(
                at: baseURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } catch {
            throw ScratchWorkspaceError.invalidBaseDirectory(reason: error.localizedDescription)
        }
    }

    private static func createStrict0700Directory(atPath path: String) throws {
        if Darwin.mkdir(path, mode_t(0o700)) != 0 {
            let err = Darwin.errno
            throw ScratchWorkspaceError.creationFailed(
                reason: String(cString: Darwin.strerror(err)),
                errnoCode: err
            )
        }

        if Darwin.chmod(path, mode_t(0o700)) != 0 {
            let err = Darwin.errno
            _ = Darwin.rmdir(path)
            throw ScratchWorkspaceError.creationFailed(
                reason: "chmod 0700 failed: \(String(cString: Darwin.strerror(err)))",
                errnoCode: err
            )
        }

        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0 else {
            let err = Darwin.errno
            _ = Darwin.rmdir(path)
            throw ScratchWorkspaceError.creationFailed(
                reason: "lstat verification failed",
                errnoCode: err
            )
        }

        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw ScratchWorkspaceError.notRegularDirectory(reason: "Created entry is not a directory")
        }

        let actualPermissions = UInt16(st.st_mode & 0o777)
        guard actualPermissions == 0o700 else {
            _ = Darwin.rmdir(path)
            throw ScratchWorkspaceError.insecurePermissions(actualOctal: actualPermissions)
        }
    }

    private static func validatedRelativeComponents(from relativePath: String) throws -> [String] {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") else {
            throw ScratchWorkspaceError.invalidRelativePath(relativePath)
        }

        let rawParts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var cleanParts: [String] = []
        cleanParts.reserveCapacity(rawParts.count)

        for part in rawParts {
            if part.isEmpty || part == "." {
                continue
            }
            if part == ".." || part.contains("\0") {
                throw ScratchWorkspaceError.invalidRelativePath(relativePath)
            }
            cleanParts.append(part)
        }

        guard !cleanParts.isEmpty else {
            throw ScratchWorkspaceError.invalidRelativePath(relativePath)
        }
        return cleanParts
    }

    private static func isSubpath(_ candidatePath: String, insideRoot rootPath: String) -> Bool {
        let canonicalCandidate = canonicalPath(candidatePath)
        let canonicalRoot = canonicalPath(rootPath)
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : "\(canonicalRoot)/"
        return canonicalCandidate.hasPrefix(prefix)
    }

    private static func removeDirectoryTreeNoFollow(atPath dirPath: String) throws {
        var dirSt = Darwin.stat()
        if Darwin.lstat(dirPath, &dirSt) != 0 {
            if Darwin.errno == ENOENT {
                return
            }
            throw ScratchWorkspaceError.cleanupFailed(reason: "lstat failed (errno \(Darwin.errno))")
        }

        let modeType = dirSt.st_mode & S_IFMT
        if modeType != S_IFDIR {
            if Darwin.unlink(dirPath) != 0 && Darwin.errno != ENOENT {
                throw ScratchWorkspaceError.cleanupFailed(reason: "unlink failed (errno \(Darwin.errno))")
            }
            return
        }

        // Ensure directory is readable/writable by owner in case a test tightened permissions inside scratch.
        if (dirSt.st_mode & 0o700) != 0o700 {
            _ = Darwin.chmod(dirPath, mode_t(0o700))
        }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: dirPath)
        } catch {
            throw ScratchWorkspaceError.cleanupFailed(reason: error.localizedDescription)
        }

        for entry in entries {
            if entry == "." || entry == ".." {
                continue
            }
            let childPath = (dirPath as NSString).appendingPathComponent(entry)
            var childSt = Darwin.stat()
            if Darwin.lstat(childPath, &childSt) != 0 {
                if Darwin.errno == ENOENT {
                    continue
                }
                throw ScratchWorkspaceError.cleanupFailed(reason: "child lstat failed (errno \(Darwin.errno))")
            }

            if (childSt.st_mode & S_IFMT) == S_IFDIR {
                try removeDirectoryTreeNoFollow(atPath: childPath)
            } else {
                if Darwin.unlink(childPath) != 0 && Darwin.errno != ENOENT {
                    _ = Darwin.chmod(childPath, mode_t(0o600))
                    if Darwin.unlink(childPath) != 0 && Darwin.errno != ENOENT {
                        throw ScratchWorkspaceError.cleanupFailed(
                            reason: "unlink child failed (errno \(Darwin.errno))"
                        )
                    }
                }
            }
        }

        if Darwin.rmdir(dirPath) != 0 && Darwin.errno != ENOENT {
            throw ScratchWorkspaceError.cleanupFailed(reason: "rmdir failed (errno \(Darwin.errno))")
        }
    }

    private static func detectedHomePathVariants() -> [String] {
        var candidates: [String] = [
            FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path,
            NSHomeDirectory()
        ]
        if let envHome = ProcessInfo.processInfo.environment["HOME"], !envHome.isEmpty {
            candidates.append(envHome)
        }
        if let pw = Darwin.getpwuid(Darwin.geteuid()), let dirPtr = pw.pointee.pw_dir {
            candidates.append(String(cString: dirPtr))
        }

        var expanded: [String] = []
        for item in candidates {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > 1 else { continue }
            let clean = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            expanded.append(clean)
            expanded.append(canonicalPath(clean))
        }
        return orderedUniqueNonEmpty(expanded)
    }

    private static func canonicalPath(_ rawPath: String) -> String {
        var normalized = (rawPath as NSString).standardizingPath
        if normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        if normalized == "/var" || normalized.hasPrefix("/var/") {
            return "/private\(normalized)"
        }
        if normalized == "/tmp" || normalized.hasPrefix("/tmp/") {
            return "/private\(normalized)"
        }
        return normalized
    }

    private static func orderedUniqueNonEmpty(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items.sorted(by: { $0.count > $1.count }) where !item.isEmpty {
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result
    }

    private static func scrubMacOSUsersSegments(in input: String) -> String {
        let prefixes = ["/private/Users/", "/Users/"]
        var current = input
        for prefix in prefixes {
            var searchStart = current.startIndex
            while let matchRange = current.range(of: prefix, range: searchStart..<current.endIndex) {
                let accountStart = matchRange.upperBound
                var accountEnd = accountStart
                while accountEnd < current.endIndex {
                    let ch = current[accountEnd]
                    if ch == "/" || ch.isWhitespace || ch == "\"" || ch == "'" || ch == ")" || ch == "]" || ch == "}" {
                        break
                    }
                    accountEnd = current.index(after: accountEnd)
                }

                let accountName = String(current[accountStart..<accountEnd])
                if !accountName.isEmpty && accountName != "Shared" {
                    let fullRange = matchRange.lowerBound..<accountEnd
                    current.replaceSubrange(fullRange, with: redactedHomePlaceholder)
                    searchStart = current.index(
                        matchRange.lowerBound,
                        offsetBy: redactedHomePlaceholder.count,
                        limitedBy: current.endIndex
                    ) ?? current.endIndex
                } else {
                    searchStart = accountEnd
                }
            }
        }
        return current
    }
}
