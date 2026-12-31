import Darwin
import Foundation
import SkydiveCore
import os

public final class EphemeralEmptyWorkdirHandle: Sendable {
    public let directoryURL: URL
    private let parentURL: URL
    private let subdirectoryName: String
    private let stateLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    fileprivate init(parentURL: URL, subdirectoryName: String) {
        self.parentURL = parentURL
        self.subdirectoryName = subdirectoryName
        self.directoryURL = parentURL.appendingPathComponent(subdirectoryName, isDirectory: true)
    }

    public var isCleanedUp: Bool { stateLock.withLock { $0 } }

    @discardableResult
    public func cleanupNow() -> Bool {
        if stateLock.withLock({ $0 }) { return true }
        let removed = Self.removeDirectorySafely(parentURL: parentURL, subdirectoryName: subdirectoryName)
        if removed { stateLock.withLock { $0 = true } }
        return removed
    }

    deinit { _ = cleanupNow() }

    fileprivate static func removeDirectorySafely(parentURL: URL, subdirectoryName: String) -> Bool {
        let parentFD: Int32
        do {
            guard let opened = try CLIIsolatedRuntimeDirectories.openVerifiedDirectoryFD(at: parentURL, createMissing: false) else { return true }
            parentFD = opened
        } catch { return false }
        defer { _ = Darwin.close(parentFD) }
        if Darwin.unlinkat(parentFD, subdirectoryName, AT_REMOVEDIR) == 0 || Darwin.errno == ENOENT { return true }
        if Darwin.errno == ENOTEMPTY || Darwin.errno == EEXIST {
            let childFD = Darwin.openat(parentFD, subdirectoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if childFD < 0 { return Darwin.errno == ENOENT }
            clearDirectoryContents(dirFD: childFD, expectedUID: Darwin.geteuid())
            _ = Darwin.close(childFD)
            return Darwin.unlinkat(parentFD, subdirectoryName, AT_REMOVEDIR) == 0 || Darwin.errno == ENOENT
        }
        return false
    }

    fileprivate static func clearDirectoryContents(dirFD: Int32, expectedUID: UInt32) {
        guard let names = try? CLIIsolatedRuntimeDirectories.listDirectoryEntries(dirFD: dirFD) else { return }
        for name in names {
            var st = Darwin.stat()
            guard Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_uid == expectedUID else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                let nestedFD = Darwin.openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if nestedFD >= 0 {
                    clearDirectoryContents(dirFD: nestedFD, expectedUID: expectedUID)
                    _ = Darwin.close(nestedFD)
                }
                _ = Darwin.unlinkat(dirFD, name, AT_REMOVEDIR)
            } else {
                _ = Darwin.unlinkat(dirFD, name, 0)
            }
        }
    }
}

public struct CLIIsolatedRuntimeDirectories: Sendable, Equatable {
    public let codexRuntimeHome: URL
    public let claudeRuntimeConfig: URL
    public let emptyWorkdir: URL
    public let ephemeralROIDir: URL

    public init(codexRuntimeHome: URL, claudeRuntimeConfig: URL, emptyWorkdir: URL, ephemeralROIDir: URL) {
        self.codexRuntimeHome = codexRuntimeHome
        self.claudeRuntimeConfig = claudeRuntimeConfig
        self.emptyWorkdir = emptyWorkdir
        self.ephemeralROIDir = ephemeralROIDir
    }

    public static let `default`: CLIIsolatedRuntimeDirectories = {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        let skydiveSupport = appSupport.appendingPathComponent("Skydive", isDirectory: true)
        return CLIIsolatedRuntimeDirectories(
            codexRuntimeHome: skydiveSupport.appendingPathComponent("codex-runtime-home", isDirectory: true),
            claudeRuntimeConfig: skydiveSupport.appendingPathComponent("claude-runtime-config", isDirectory: true),
            emptyWorkdir: skydiveSupport.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: caches.appendingPathComponent("app.skydive/ephemeral-roi", isDirectory: true)
        )
    }()

    public func runtimeDirectory(for kind: CLIRuntimeKind) -> URL {
        switch kind {
        case .codexCLI: return codexRuntimeHome
        case .claudeCodeCLI: return claudeRuntimeConfig
        }
    }

    public func ensureIsolatedDirectory(_ url: URL) throws {
        guard let fd = try Self.openVerifiedDirectoryFD(at: url, createMissing: true) else {
            throw CLISubprocessError.ioFailure("Failed to open isolated directory '\(url.path)'.")
        }
        _ = Darwin.close(fd)
    }

    public func ensureIsolatedEmptyDirectory(_ url: URL) throws {
        guard let fd = try Self.openVerifiedDirectoryFD(at: url, createMissing: false) else {
            throw CLISubprocessError.ioFailure("Isolated empty directory '\(url.path)' does not exist.")
        }
        defer { _ = Darwin.close(fd) }
        try Self.assertDirectoryIsEmpty(dirFD: fd, displayPath: url.path)
    }

    public func allocateFreshEmptyWorkdir() throws -> EphemeralEmptyWorkdirHandle {
        guard let parentFD = try Self.openVerifiedDirectoryFD(at: emptyWorkdir, createMissing: true) else {
            throw CLISubprocessError.ioFailure("Failed to open empty workdir parent '\(emptyWorkdir.path)'.")
        }
        defer { _ = Darwin.close(parentFD) }

        let subdirName = UUID().uuidString.lowercased()
        guard Darwin.mkdirat(parentFD, subdirName, mode_t(0o700)) == 0 else {
            throw CLISubprocessError.ioFailure("mkdirat failed for per-process empty workdir (errno \(Darwin.errno)).")
        }
        let childFD = Darwin.openat(parentFD, subdirName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard childFD >= 0 else {
            let err = Darwin.errno
            _ = Darwin.unlinkat(parentFD, subdirName, AT_REMOVEDIR)
            throw CLISubprocessError.ioFailure("openat failed for per-process empty workdir (errno \(err)).")
        }
        defer { _ = Darwin.close(childFD) }

        let expectedUID = Darwin.geteuid()
        do {
            try Self.verifyAndTightenLeafFD(
                childFD,
                displayPath: emptyWorkdir.appendingPathComponent(subdirName, isDirectory: true).path,
                expectedUID: expectedUID
            )
            try Self.assertDirectoryIsEmpty(dirFD: childFD, displayPath: emptyWorkdir.appendingPathComponent(subdirName).path)
        } catch {
            _ = Darwin.unlinkat(parentFD, subdirName, AT_REMOVEDIR)
            throw error
        }
        return EphemeralEmptyWorkdirHandle(parentURL: emptyWorkdir, subdirectoryName: subdirName)
    }

    fileprivate static func openVerifiedDirectoryFD(at url: URL, createMissing: Bool) throws -> Int32? {
        guard url.isFileURL else {
            throw CLISubprocessError.invalidPath("Directory URL must be a file URL.")
        }
        let rawComponents = url.pathComponents
        guard !rawComponents.isEmpty, rawComponents != ["/"], !url.path.isEmpty, url.path != "/" else {
            throw CLISubprocessError.invalidPath("Directory path must not be empty or '/'.")
        }
        let relativeComponents = rawComponents.filter { $0 != "/" }
        if relativeComponents.contains("..") {
            throw CLISubprocessError.invalidPath("Parent traversal ('..') is prohibited.")
        }
        if relativeComponents.contains(".") {
            throw CLISubprocessError.invalidPath("Relative component ('.') is prohibited.")
        }
        guard !relativeComponents.isEmpty else {
            throw CLISubprocessError.invalidPath("Directory path has no path components.")
        }

        // Canonicalize ONLY macOS root symlinks `/var` -> `/private/var` and `/tmp` -> `/private/tmp`
        // while preserving original display paths in error messages.
        let walkSteps: [(component: String, displayPath: String)]
        if relativeComponents[0] == "var" || relativeComponents[0] == "tmp" {
            let rootAlias = relativeComponents[0]
            var steps: [(String, String)] = [
                ("private", "/private"),
                (rootAlias, "/\(rootAlias)")
            ]
            var currentDisplay = "/\(rootAlias)"
            for comp in relativeComponents.dropFirst() {
                currentDisplay += "/\(comp)"
                steps.append((comp, currentDisplay))
            }
            walkSteps = steps
        } else {
            var steps: [(String, String)] = []
            var currentDisplay = ""
            for comp in relativeComponents {
                currentDisplay += "/\(comp)"
                steps.append((comp, currentDisplay))
            }
            walkSteps = steps
        }

        var currentFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard currentFD >= 0 else {
            throw CLISubprocessError.ioFailure("Failed to open root directory '/' (errno \(Darwin.errno)).")
        }
        let expectedUID = Darwin.geteuid()

        for (index, step) in walkSteps.enumerated() {
            let isLeaf = (index == walkSteps.count - 1)
            var nextFD = Darwin.openat(currentFD, step.component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let openErr = Darwin.errno
                if openErr == ELOOP || openErr == ENOTDIR {
                    var lst = Darwin.stat()
                    if Darwin.fstatat(currentFD, step.component, &lst, AT_SYMLINK_NOFOLLOW) == 0,
                       (lst.st_mode & S_IFMT) == S_IFLNK {
                        _ = Darwin.close(currentFD)
                        throw CLISubprocessError.symbolicLinkRejected(step.displayPath)
                    }
                    _ = Darwin.close(currentFD)
                    throw CLISubprocessError.notADirectory(step.displayPath)
                }
                if openErr == ENOENT {
                    guard createMissing else {
                        _ = Darwin.close(currentFD)
                        return nil
                    }
                    if Darwin.mkdirat(currentFD, step.component, mode_t(0o700)) != 0, Darwin.errno != EEXIST {
                        let mkErr = Darwin.errno
                        _ = Darwin.close(currentFD)
                        throw CLISubprocessError.ioFailure("mkdirat failed for '\(step.displayPath)' (errno \(mkErr)).")
                    }
                    nextFD = Darwin.openat(currentFD, step.component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if nextFD < 0 {
                        let reopenErr = Darwin.errno
                        var lst = Darwin.stat()
                        if (reopenErr == ELOOP || reopenErr == ENOTDIR),
                           Darwin.fstatat(currentFD, step.component, &lst, AT_SYMLINK_NOFOLLOW) == 0,
                           (lst.st_mode & S_IFMT) == S_IFLNK {
                            _ = Darwin.close(currentFD)
                            throw CLISubprocessError.symbolicLinkRejected(step.displayPath)
                        }
                        _ = Darwin.close(currentFD)
                        if reopenErr == ENOTDIR {
                            throw CLISubprocessError.notADirectory(step.displayPath)
                        }
                        throw CLISubprocessError.ioFailure("openat failed for '\(step.displayPath)' (errno \(reopenErr)).")
                    }
                } else {
                    _ = Darwin.close(currentFD)
                    throw CLISubprocessError.ioFailure("openat failed for '\(step.displayPath)' (errno \(openErr)).")
                }
            }

            _ = Darwin.close(currentFD)
            currentFD = nextFD

            do {
                if isLeaf {
                    try verifyAndTightenLeafFD(currentFD, displayPath: step.displayPath, expectedUID: expectedUID)
                } else {
                    try verifyAncestorFD(currentFD, displayPath: step.displayPath, expectedUID: expectedUID)
                }
            } catch {
                _ = Darwin.close(currentFD)
                throw error
            }
        }
        return currentFD
    }

    private static func verifyAncestorFD(_ fd: Int32, displayPath: String, expectedUID: UInt32) throws {
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw CLISubprocessError.ioFailure("fstat failed for '\(displayPath)' (errno \(Darwin.errno)).")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw CLISubprocessError.notADirectory(displayPath)
        }
        guard st.st_uid == expectedUID || st.st_uid == 0 else {
            throw CLISubprocessError.unsafeOwnership(expectedUID: expectedUID, actualUID: st.st_uid)
        }
        let mode = UInt16(st.st_mode & 0o777)
        if st.st_uid == 0 {
            let hasSticky = (st.st_mode & S_ISVTX) != 0
            if (mode & 0o022) != 0 && !hasSticky {
                throw CLISubprocessError.unsafePermissions(path: displayPath, posixMode: mode)
            }
        } else if (mode & 0o022) != 0 {
            throw CLISubprocessError.unsafePermissions(path: displayPath, posixMode: mode)
        }
    }

    private static func verifyAndTightenLeafFD(_ fd: Int32, displayPath: String, expectedUID: UInt32) throws {
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw CLISubprocessError.ioFailure("fstat failed for '\(displayPath)' (errno \(Darwin.errno)).")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw CLISubprocessError.notADirectory(displayPath)
        }
        guard st.st_uid == expectedUID else {
            throw CLISubprocessError.unsafeOwnership(expectedUID: expectedUID, actualUID: st.st_uid)
        }
        if (st.st_mode & 0o777) != 0o700 {
            guard Darwin.fchmod(fd, mode_t(0o700)) == 0 else {
                throw CLISubprocessError.ioFailure("fchmod(0700) failed for '\(displayPath)' (errno \(Darwin.errno)).")
            }
        }
        var verified = Darwin.stat()
        guard Darwin.fstat(fd, &verified) == 0 else {
            throw CLISubprocessError.ioFailure("Verification fstat failed for '\(displayPath)' (errno \(Darwin.errno)).")
        }
        guard (verified.st_mode & S_IFMT) == S_IFDIR else {
            throw CLISubprocessError.notADirectory(displayPath)
        }
        guard verified.st_uid == expectedUID else {
            throw CLISubprocessError.unsafeOwnership(expectedUID: expectedUID, actualUID: verified.st_uid)
        }
        let mode = UInt16(verified.st_mode & 0o777)
        guard mode == 0o700 else {
            throw CLISubprocessError.unsafePermissions(path: displayPath, posixMode: mode)
        }
    }

    fileprivate static func listDirectoryEntries(dirFD: Int32) throws -> [String] {
        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0, let dir = Darwin.fdopendir(dupFD) else {
            let err = Darwin.errno
            if dupFD >= 0 { _ = Darwin.close(dupFD) }
            throw CLISubprocessError.ioFailure("fdopendir failed (errno \(err)).")
        }
        defer { _ = Darwin.closedir(dir) }
        var result: [String] = []
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { result.append(name) }
        }
        return result
    }

    private static func assertDirectoryIsEmpty(dirFD: Int32, displayPath: String) throws {
        if try !listDirectoryEntries(dirFD: dirFD).isEmpty {
            throw CLISubprocessError.ioFailure("Per-process empty workdir '\(displayPath)' is not empty.")
        }
    }
}

internal final class ActiveROISessionRegistry: Sendable {
    static let shared = ActiveROISessionRegistry()
    private let activeNames = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    func register(_ sessionName: String) { activeNames.withLock { _ = $0.insert(sessionName) } }
    func unregister(_ sessionName: String) { activeNames.withLock { _ = $0.remove(sessionName) } }
    func isActive(_ sessionName: String) -> Bool { activeNames.withLock { $0.contains(sessionName) } }
}

internal final class ROISessionDirectoryLease: Sendable {
    fileprivate static let sessionLockFilename = ".session.lock"
    let parentURL: URL
    let sessionName: String
    let sessionDirectoryURL: URL
    private let lockFDState = OSAllocatedUnfairLock<Int32?>(initialState: nil)

    init(parentURL: URL, sessionName: String) {
        self.parentURL = parentURL
        self.sessionName = sessionName
        self.sessionDirectoryURL = parentURL.appendingPathComponent(sessionName, isDirectory: true)
        ActiveROISessionRegistry.shared.register(sessionName)
    }

    fileprivate static func tryExclusiveFlock(_ fd: Int32) -> Bool {
        guard let sym = Darwin.dlsym(UnsafeMutableRawPointer(bitPattern: -2), "flock") else { return false }
        let fn = unsafeBitCast(sym, to: (@convention(c) (Int32, Int32) -> Int32).self)
        return fn(fd, LOCK_EX | LOCK_NB) == 0
    }

    func ensureCrossProcessLock(inSessionFD sessionFD: Int32) throws {
        if lockFDState.withLock({ $0 != nil }) { return }
        let fd = Darwin.openat(sessionFD, Self.sessionLockFilename, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw CLISubprocessError.ioFailure("Failed to open ROI session lock (errno \(Darwin.errno)).")
        }
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0, Self.tryExclusiveFlock(fd) else {
            let err = Darwin.errno
            _ = Darwin.close(fd)
            throw CLISubprocessError.ioFailure("Failed to lock ROI session directory (errno \(err)).")
        }
        let installed = lockFDState.withLock { state -> Bool in
            if state != nil { return false }
            state = fd
            return true
        }
        if !installed { _ = Darwin.close(fd) }
    }

    deinit {
        ActiveROISessionRegistry.shared.unregister(sessionName)
        let heldFD = lockFDState.withLock { let f = $0; $0 = nil; return f }
        if let parentFD = try? CLIIsolatedRuntimeDirectories.openVerifiedDirectoryFD(at: parentURL, createMissing: false) {
            if heldFD != nil {
                let subFD = Darwin.openat(parentFD, sessionName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if subFD >= 0 {
                    _ = Darwin.unlinkat(subFD, Self.sessionLockFilename, 0)
                    _ = Darwin.close(subFD)
                }
            }
            if let heldFD { _ = Darwin.close(heldFD) }
            _ = Darwin.unlinkat(parentFD, sessionName, AT_REMOVEDIR)
            _ = Darwin.close(parentFD)
        } else if let heldFD {
            _ = Darwin.close(heldFD)
        }
    }
}

public final class EphemeralROIScratchHandle: Sendable {
    public let fileURL: URL
    private let lease: ROISessionDirectoryLease?
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var isUnlinked = false
        var lastUnlinkErrno: Int32? = nil
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
        self.lease = nil
    }

    internal init(fileURL: URL, lease: ROISessionDirectoryLease) {
        self.fileURL = fileURL
        self.lease = lease
    }

    public var isUnlinked: Bool {
        stateLock.withLock { $0.isUnlinked }
    }

    public var lastUnlinkErrorCode: Int32? {
        stateLock.withLock { $0.lastUnlinkErrno }
    }

    @discardableResult
    public func unlinkNow() -> Bool {
        if stateLock.withLock({ $0.isUnlinked }) { return true }
        if Darwin.unlink(fileURL.path) == 0 || Darwin.errno == ENOENT {
            stateLock.withLock {
                $0.isUnlinked = true
                $0.lastUnlinkErrno = nil
            }
            return true
        }
        let err = Darwin.errno
        stateLock.withLock {
            $0.isUnlinked = false
            $0.lastUnlinkErrno = err
        }
        return false
    }

    deinit {
        _ = unlinkNow()
    }
}

public struct EphemeralROIScratchManager: Sendable {
    public let directories: CLIIsolatedRuntimeDirectories
    public let sessionID: UUID
    private let lease: ROISessionDirectoryLease

    public var sessionDirectoryURL: URL {
        lease.sessionDirectoryURL
    }

    public init(directories: CLIIsolatedRuntimeDirectories = .default) {
        let id = UUID()
        self.directories = directories
        self.sessionID = id
        self.lease = ROISessionDirectoryLease(
            parentURL: directories.ephemeralROIDir,
            sessionName: id.uuidString.lowercased()
        )
    }

    public func writeEphemeralPNG(_ pngData: Data) throws -> EphemeralROIScratchHandle {
        guard let sessionFD = try CLIIsolatedRuntimeDirectories.openVerifiedDirectoryFD(
            at: sessionDirectoryURL, createMissing: true
        ) else {
            throw CLISubprocessError.ioFailure("Failed to open ephemeral ROI session directory.")
        }
        defer { _ = Darwin.close(sessionFD) }
        try lease.ensureCrossProcessLock(inSessionFD: sessionFD)

        let filename = "roi-\(UUID().uuidString.lowercased()).png"
        let fileURL = sessionDirectoryURL.appendingPathComponent(filename, isDirectory: false)
        let fd = Darwin.openat(sessionFD, filename, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw CLISubprocessError.ioFailure("Failed to create ephemeral ROI file (errno \(Darwin.errno)).")
        }
        var closed = false
        var succeeded = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            if !succeeded { _ = Darwin.unlinkat(sessionFD, filename, 0) }
        }
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw CLISubprocessError.ioFailure("fchmod(0600) failed for ephemeral ROI (errno \(Darwin.errno)).")
        }
        try pngData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if Darwin.errno == EINTR { continue }
                    throw CLISubprocessError.ioFailure("write failed for ephemeral ROI (errno \(Darwin.errno)).")
                }
                offset += written
                remaining -= written
            }
        }
        closed = true
        guard Darwin.close(fd) == 0 else {
            throw CLISubprocessError.ioFailure("close failed for ephemeral ROI (errno \(Darwin.errno)).")
        }
        succeeded = true
        return EphemeralROIScratchHandle(fileURL: fileURL, lease: lease)
    }

    @discardableResult
    public func sweepStalePNGFiles() throws -> Int {
        guard let rootFD = try CLIIsolatedRuntimeDirectories.openVerifiedDirectoryFD(
            at: directories.ephemeralROIDir,
            createMissing: false
        ) else {
            return 0
        }
        defer { _ = Darwin.close(rootFD) }

        let expectedUID = Darwin.geteuid()
        let entries = (try? CLIIsolatedRuntimeDirectories.listDirectoryEntries(dirFD: rootFD)) ?? []
        var removedCount = 0
        for name in entries {
            var st = Darwin.stat()
            guard Darwin.fstatat(rootFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK || st.st_uid != expectedUID { continue }
            if fileType == S_IFREG, name.lowercased().hasSuffix(".png") {
                if Darwin.unlinkat(rootFD, name, 0) == 0 { removedCount += 1 }
            } else if fileType == S_IFDIR {
                if ActiveROISessionRegistry.shared.isActive(name) { continue }
                let subFD = Darwin.openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard subFD >= 0 else { continue }
                let lockFD = Darwin.openat(subFD, ROISessionDirectoryLease.sessionLockFilename, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                guard lockFD >= 0 else { _ = Darwin.close(subFD); continue }
                var lockSt = Darwin.stat(), pathSt = Darwin.stat()
                let canSweep = Darwin.fstat(lockFD, &lockSt) == 0
                    && (lockSt.st_mode & S_IFMT) == S_IFREG && lockSt.st_uid == expectedUID
                    && ROISessionDirectoryLease.tryExclusiveFlock(lockFD)
                    && Darwin.fstatat(subFD, ROISessionDirectoryLease.sessionLockFilename, &pathSt, AT_SYMLINK_NOFOLLOW) == 0
                    && pathSt.st_dev == lockSt.st_dev && pathSt.st_ino == lockSt.st_ino
                guard canSweep else { _ = Darwin.close(lockFD); _ = Darwin.close(subFD); continue }
                removedCount += sweepRegularPNGs(inDirFD: subFD, expectedUID: expectedUID)
                _ = Darwin.unlinkat(subFD, ROISessionDirectoryLease.sessionLockFilename, 0)
                _ = Darwin.close(lockFD)
                _ = Darwin.close(subFD)
                _ = Darwin.unlinkat(rootFD, name, AT_REMOVEDIR)
            }
        }
        return removedCount
    }

    private func sweepRegularPNGs(inDirFD dirFD: Int32, expectedUID: UInt32) -> Int {
        var count = 0
        let entries = (try? CLIIsolatedRuntimeDirectories.listDirectoryEntries(dirFD: dirFD)) ?? []
        for name in entries where name.lowercased().hasSuffix(".png") {
            var st = Darwin.stat()
            guard Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == expectedUID else { continue }
            if Darwin.unlinkat(dirFD, name, 0) == 0 { count += 1 }
        }
        return count
    }
}
