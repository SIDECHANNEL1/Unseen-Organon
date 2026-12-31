import Darwin
import Foundation
import Security
import SkydiveCore
import os

public struct OpenCodeVerifiedBinaryIdentity: Sendable, Equatable {
    public let resolvedPath: String
    public let deviceID: dev_t
    public let inodeNumber: ino_t
    public let cdHash: Data?
    public init(resolvedPath: String, deviceID: dev_t, inodeNumber: ino_t, cdHash: Data?) {
        self.resolvedPath = resolvedPath; self.deviceID = deviceID; self.inodeNumber = inodeNumber; self.cdHash = cdHash
    }
}

public protocol OpenCodeBinaryVerifying: Sendable {
    func verifyOpenCode(explicitPath: String?) -> CLIRuntimeBinaryVerification
    func verifyRunningOpenCodeProcess(pid: pid_t) -> CLIRuntimeBinaryVerification
    func captureVerifiedBinaryIdentity(atPath path: String) -> OpenCodeVerifiedBinaryIdentity?
    func verifyRunningOpenCodeProcess(pid: pid_t, expectedIdentity: OpenCodeVerifiedBinaryIdentity?) -> CLIRuntimeBinaryVerification
}

public enum OpenCodeBinaryResolver: Sendable {
    public static let expectedIdentity = CLIRuntimeExpectedIdentity(teamIdentifier: "5NZ4Q7NXJ4", signingIdentifier: "opencode")

    public static func resolveExecutablePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        var dirs: [URL] = []; var seen: Set<String> = []
        func appendUnique(_ url: URL) {
            let p = url.standardizedFileURL.path
            if !p.isEmpty, seen.insert(p).inserted { dirs.append(url.standardizedFileURL) }
        }
        if let rawPath = environment["PATH"], !rawPath.isEmpty {
            for entry in rawPath.split(separator: ":") where !entry.isEmpty {
                appendUnique(URL(fileURLWithPath: String(entry), isDirectory: true))
            }
        }
        appendUnique(homeDirectory.appendingPathComponent(".local/bin", isDirectory: true))
        for p in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] { appendUnique(URL(fileURLWithPath: p, isDirectory: true)) }
        let fm = FileManager.default
        for dir in dirs {
            let candidate = dir.appendingPathComponent("opencode", isDirectory: false).path
            guard fm.isExecutableFile(atPath: candidate) else { continue }
            let realPath = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            if fm.isExecutableFile(atPath: realPath) { return realPath }
        }
        return nil
    }
}

extension CLIBinarySignatureVerifier: OpenCodeBinaryVerifying {
    public func verifyOpenCode(explicitPath: String?) -> CLIRuntimeBinaryVerification {
        let candidatePath: String? = (explicitPath.flatMap { let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t })
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } ?? OpenCodeBinaryResolver.resolveExecutablePath()
        guard let resolvedPath = candidatePath else {
            return CLIRuntimeBinaryVerification(isValidOfficialSignature: false, diagnosticMessage: "Official opencode native binary was not found on this Mac.")
        }
        let fd = Darwin.open(resolvedPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            return CLIRuntimeBinaryVerification(resolvedPath: resolvedPath, isValidOfficialSignature: false, diagnosticMessage: "Unable to open opencode binary safely (errno \(Darwin.errno)).")
        }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return CLIRuntimeBinaryVerification(resolvedPath: resolvedPath, isValidOfficialSignature: false, diagnosticMessage: "opencode executable path is not a regular file.")
        }
        let expected = OpenCodeBinaryResolver.expectedIdentity
        return verifyExecutable(atPath: resolvedPath, expectedTeamID: expected.teamIdentifier, expectedIdentifier: expected.signingIdentifier)
    }

    public func captureVerifiedBinaryIdentity(atPath path: String) -> OpenCodeVerifiedBinaryIdentity? {
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let fd = Darwin.open(resolvedPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let expected = OpenCodeBinaryResolver.expectedIdentity
        guard verifyExecutable(atPath: resolvedPath, expectedTeamID: expected.teamIdentifier, expectedIdentifier: expected.signingIdentifier).isValidOfficialSignature else { return nil }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: resolvedPath) as CFURL, SecCSFlags(), &staticCode) == errSecSuccess, let code = staticCode,
              let cdHash = Self.extractCDHash(from: code) else { return nil }
        var stAfter = Darwin.stat()
        guard Darwin.lstat(resolvedPath, &stAfter) == 0, stAfter.st_dev == st.st_dev, stAfter.st_ino == st.st_ino else { return nil }
        return OpenCodeVerifiedBinaryIdentity(resolvedPath: resolvedPath, deviceID: st.st_dev, inodeNumber: st.st_ino, cdHash: cdHash)
    }

    public func verifyRunningOpenCodeProcess(pid: pid_t) -> CLIRuntimeBinaryVerification {
        let expected = OpenCodeBinaryResolver.expectedIdentity
        return verifyRunningProcess(pid: pid, expectedTeamID: expected.teamIdentifier, expectedIdentifier: expected.signingIdentifier)
    }

    public func verifyRunningOpenCodeProcess(pid: pid_t, expectedIdentity: OpenCodeVerifiedBinaryIdentity?) -> CLIRuntimeBinaryVerification {
        let base = verifyRunningOpenCodeProcess(pid: pid)
        guard base.isValidOfficialSignature else { return base }
        var liveCDHash: Data?
        var guestCode: SecCode?; var staticCode: SecStaticCode?
        let attrs: CFDictionary = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        if SecCodeCopyGuestWithAttributes(nil, attrs, SecCSFlags(), &guestCode) == errSecSuccess, let guest = guestCode,
           SecCodeCopyStaticCode(guest, SecCSFlags(), &staticCode) == errSecSuccess, let code = staticCode {
            liveCDHash = Self.extractCDHash(from: code)
        }
        return Self.validateRunningProcessIdentity(base: base, liveCDHash: liveCDHash, expectedIdentity: expectedIdentity)
    }

    internal static func validateRunningProcessIdentity(
        base: CLIRuntimeBinaryVerification,
        liveCDHash: Data?,
        expectedIdentity: OpenCodeVerifiedBinaryIdentity?
    ) -> CLIRuntimeBinaryVerification {
        guard base.isValidOfficialSignature else { return base }
        func fail(_ msg: String) -> CLIRuntimeBinaryVerification {
            CLIRuntimeBinaryVerification(resolvedPath: base.resolvedPath, teamIdentifier: base.teamIdentifier, signingIdentifier: base.signingIdentifier, isValidOfficialSignature: false, diagnosticMessage: msg)
        }
        guard let expectedIdentity else {
            return fail("Missing pre-launch identity for OpenCode binary.")
        }
        guard let expectedCDHash = expectedIdentity.cdHash, !expectedCDHash.isEmpty else {
            return fail("Missing pre-launch CDHash for OpenCode binary.")
        }
        guard let liveCDHash, liveCDHash == expectedCDHash else {
            return fail("Running OpenCode CDHash does not match pre-launch binary.")
        }
        guard let livePath = base.resolvedPath, !livePath.isEmpty else {
            return fail("Missing resolved executable path for running OpenCode process.")
        }
        let stdLive = URL(fileURLWithPath: livePath).resolvingSymlinksInPath().path
        var st = Darwin.stat()
        guard stdLive == expectedIdentity.resolvedPath, Darwin.lstat(stdLive, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_dev == expectedIdentity.deviceID, st.st_ino == expectedIdentity.inodeNumber else {
            return fail("Running OpenCode executable identity changed after launch.")
        }
        return base
    }

    private static func extractCDHash(from code: SecStaticCode) -> Data? {
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any], let cdHash = info[kSecCodeInfoUnique as String] as? Data, !cdHash.isEmpty else {
            return nil
        }
        return cdHash
    }
}

public protocol OpenCodeLoopbackOwnershipVerifying: Sendable {
    func isLoopbackPort(_ port: UInt16, ownedByPID pid: pid_t) -> Bool
}

public struct DarwinLoopbackPortOwnershipVerifier: OpenCodeLoopbackOwnershipVerifying, Sendable {
    public init() {}

    public func isLoopbackPort(_ port: UInt16, ownedByPID pid: pid_t) -> Bool {
        guard pid > 0, port > 0 else { return false }
        let estimatedBytes = Darwin.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimatedBytes > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fdInfos = [proc_fdinfo](repeating: proc_fdinfo(), count: max((Int(estimatedBytes) / stride) * 2 + 16, 32))
        let bufferBytes = Int32(fdInfos.count * stride)
        let actualBytes = fdInfos.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return 0 }
            return Darwin.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, base, bufferBytes)
        }
        guard actualBytes > 0 else { return false }
        let entryCount = Int(actualBytes) / stride
        let expectedPortBE = port.bigEndian
        let expectedLoopbackBE = UInt32(0x7F000001).bigEndian
        let socketInfoSize = Int32(MemoryLayout<socket_fdinfo>.size)

        for index in 0..<entryCount {
            let entry = fdInfos[index]
            guard entry.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { continue }
            var sockInfo = socket_fdinfo()
            let readBytes = withUnsafeMutableBytes(of: &sockInfo) { raw -> Int32 in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDSOCKETINFO, base, socketInfoSize)
            }
            guard readBytes >= socketInfoSize else { continue }
            let psi = sockInfo.psi
            guard psi.soi_kind == Int32(SOCKINFO_TCP), psi.soi_family == AF_INET else { continue }
            let tcp = psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
            let rawLocalPort = tcp.tcpsi_ini.insi_lport
            guard (rawLocalPort & ~0xFFFF) == 0, UInt16(truncatingIfNeeded: rawLocalPort) == expectedPortBE else { continue }
            if tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == expectedLoopbackBE { return true }
        }
        return false
    }
}

internal enum OpenCodeDirectoryContainment {
    static func openVerifiedDirectoryFD(at url: URL, createMissing: Bool) throws -> Int32? {
        guard url.isFileURL else { throw CLISubprocessError.invalidPath("Directory URL must be a file URL.") }
        let rawComponents = url.pathComponents
        guard !rawComponents.isEmpty, rawComponents != ["/"], !url.path.isEmpty, url.path != "/" else {
            throw CLISubprocessError.invalidPath("Directory path must not be empty or '/'.")
        }
        let relative = rawComponents.filter { $0 != "/" }
        guard !relative.isEmpty, !relative.contains(".."), !relative.contains(".") else {
            throw CLISubprocessError.invalidPath("Invalid or traversing directory path component.")
        }
        // Canonicalize ONLY macOS root symlinks /var -> /private/var and /tmp -> /private/tmp.
        var walkSteps: [(component: String, displayPath: String)] = []
        var display = ""
        if relative[0] == "var" || relative[0] == "tmp" {
            walkSteps = [("private", "/private"), (relative[0], "/\(relative[0])")]
            display = "/\(relative[0])"
            for comp in relative.dropFirst() { display += "/\(comp)"; walkSteps.append((comp, display)) }
        } else {
            for comp in relative { display += "/\(comp)"; walkSteps.append((comp, display)) }
        }

        var currentFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard currentFD >= 0 else { throw CLISubprocessError.ioFailure("Failed to open '/' (errno \(Darwin.errno)).") }
        let expectedUID = Darwin.geteuid()
        for (index, step) in walkSteps.enumerated() {
            var nextFD = Darwin.openat(currentFD, step.component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let openErr = Darwin.errno
                if openErr == ELOOP || openErr == ENOTDIR {
                    let isLink = isSymlinkAt(parentFD: currentFD, name: step.component)
                    _ = Darwin.close(currentFD)
                    throw isLink ? CLISubprocessError.symbolicLinkRejected(step.displayPath) : CLISubprocessError.notADirectory(step.displayPath)
                }
                guard openErr == ENOENT else {
                    _ = Darwin.close(currentFD); throw CLISubprocessError.ioFailure("openat failed for '\(step.displayPath)' (errno \(openErr)).")
                }
                guard createMissing else { _ = Darwin.close(currentFD); return nil }
                if Darwin.mkdirat(currentFD, step.component, mode_t(0o700)) != 0, Darwin.errno != EEXIST {
                    let mkErr = Darwin.errno; _ = Darwin.close(currentFD)
                    throw CLISubprocessError.ioFailure("mkdirat failed for '\(step.displayPath)' (errno \(mkErr)).")
                }
                nextFD = Darwin.openat(currentFD, step.component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if nextFD < 0 {
                    let err = Darwin.errno; let isLink = (err == ELOOP || err == ENOTDIR) && isSymlinkAt(parentFD: currentFD, name: step.component)
                    _ = Darwin.close(currentFD)
                    if isLink { throw CLISubprocessError.symbolicLinkRejected(step.displayPath) }
                    if err == ENOTDIR { throw CLISubprocessError.notADirectory(step.displayPath) }
                    throw CLISubprocessError.ioFailure("openat failed for '\(step.displayPath)' (errno \(err)).")
                }
            }
            _ = Darwin.close(currentFD); currentFD = nextFD
            do {
                if index == walkSteps.count - 1 { try verifyAndTightenLeafFD(currentFD, displayPath: step.displayPath, expectedUID: expectedUID) }
                else { try verifyAncestorFD(currentFD, displayPath: step.displayPath, expectedUID: expectedUID) }
            } catch { _ = Darwin.close(currentFD); throw error }
        }
        return currentFD
    }

    static func atomicWriteConfigFile(inDirFD dirFD: Int32, fileName: String, displayPath: String, contents: Data) throws {
        var existingStat = Darwin.stat()
        if Darwin.fstatat(dirFD, fileName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
            let fileType = existingStat.st_mode & S_IFMT
            if fileType == S_IFLNK { throw CLISubprocessError.symbolicLinkRejected(displayPath) }
            guard fileType == S_IFREG else { throw CLISubprocessError.ioFailure("Refusing non-regular file at '\(displayPath)'.") }
        }
        let tempName = ".\(fileName).tmp.\(UUID().uuidString.lowercased())"
        let fd = Darwin.openat(dirFD, tempName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw CLISubprocessError.ioFailure("Failed to create temp config file (errno \(Darwin.errno)).") }
        var closed = false; var committed = false
        defer { if !closed { _ = Darwin.close(fd) }; if !committed { _ = Darwin.unlinkat(dirFD, tempName, 0) } }
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw CLISubprocessError.ioFailure("fchmod(0600) failed for temp config file (errno \(Darwin.errno)).")
        }
        try contents.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0; var remaining = rawBuffer.count
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if Darwin.errno == EINTR { continue }
                    throw CLISubprocessError.ioFailure("write failed for temp config file (errno \(Darwin.errno)).")
                }
                offset += written; remaining -= written
            }
        }
        closed = true
        guard Darwin.close(fd) == 0 else { throw CLISubprocessError.ioFailure("close failed for temp config file (errno \(Darwin.errno)).") }
        guard Darwin.renameat(dirFD, tempName, dirFD, fileName) == 0 else {
            throw CLISubprocessError.ioFailure("renameat failed for '\(displayPath)' (errno \(Darwin.errno)).")
        }
        committed = true
    }

    private static func isSymlinkAt(parentFD: Int32, name: String) -> Bool {
        var lst = Darwin.stat()
        return Darwin.fstatat(parentFD, name, &lst, AT_SYMLINK_NOFOLLOW) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK
    }

    private static func verifyAncestorFD(_ fd: Int32, displayPath: String, expectedUID: UInt32) throws {
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else { throw CLISubprocessError.ioFailure("fstat failed for '\(displayPath)' (errno \(Darwin.errno)).") }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw CLISubprocessError.notADirectory(displayPath) }
        guard st.st_uid == expectedUID || st.st_uid == 0 else { throw CLISubprocessError.unsafeOwnership(expectedUID: expectedUID, actualUID: st.st_uid) }
        let mode = UInt16(st.st_mode & 0o777)
        if st.st_uid == 0 {
            if (mode & 0o022) != 0 && (st.st_mode & S_ISVTX) == 0 { throw CLISubprocessError.unsafePermissions(path: displayPath, posixMode: mode) }
        } else if (mode & 0o022) != 0 { throw CLISubprocessError.unsafePermissions(path: displayPath, posixMode: mode) }
    }

    private static func verifyAndTightenLeafFD(_ fd: Int32, displayPath: String, expectedUID: UInt32) throws {
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else { throw CLISubprocessError.ioFailure("fstat failed for '\(displayPath)' (errno \(Darwin.errno)).") }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw CLISubprocessError.notADirectory(displayPath) }
        guard st.st_uid == expectedUID else { throw CLISubprocessError.unsafeOwnership(expectedUID: expectedUID, actualUID: st.st_uid) }
        if (st.st_mode & 0o777) != 0o700, Darwin.fchmod(fd, mode_t(0o700)) != 0 {
            throw CLISubprocessError.ioFailure("fchmod(0700) failed for '\(displayPath)' (errno \(Darwin.errno)).")
        }
        var verified = Darwin.stat()
        guard Darwin.fstat(fd, &verified) == 0 else { throw CLISubprocessError.ioFailure("Verification fstat failed for '\(displayPath)'.") }
        guard (verified.st_mode & S_IFMT) == S_IFDIR, verified.st_uid == expectedUID, UInt16(verified.st_mode & 0o777) == 0o700 else {
            throw CLISubprocessError.unsafePermissions(path: displayPath, posixMode: UInt16(verified.st_mode & 0o777))
        }
    }
}

internal final class OpenCodeSharedPreflight: Sendable {
    enum Registration {
        case cancelled
        case immediate(Result<OpenCodeResolvedTarget, Error>)
        case waiting(UUID)
    }

    let instanceID: UUID
    private let operation: @Sendable () async throws -> OpenCodeResolvedTarget
    private let onFinishForTesting: (@Sendable () -> Void)?
    private struct State {
        var started = false
        var result: Result<OpenCodeResolvedTarget, Error>?
        var activeWaiters: Set<UUID> = []
        var cancelledWaiters: Set<UUID> = []
        var continuations: [UUID: CheckedContinuation<OpenCodeResolvedTarget, Error>] = [:]
        var task: Task<Void, Never>?
    }
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    init(instanceID: UUID, onFinishForTesting: (@Sendable () -> Void)? = nil, operation: @escaping @Sendable () async throws -> OpenCodeResolvedTarget) {
        self.instanceID = instanceID
        self.onFinishForTesting = onFinishForTesting
        self.operation = operation
    }

    func registerWaiterAndStartIfNeeded(abortToken: AbortToken) -> Registration {
        let op = self.operation
        return stateLock.withLock { state in
            if abortToken.isAborted || Task.isCancelled { return .cancelled }
            if let finished = state.result { return .immediate(finished) }
            let waiterID = UUID()
            state.activeWaiters.insert(waiterID)
            if !state.started {
                state.started = true
                state.task = Task { [self] in
                    let outcome: Result<OpenCodeResolvedTarget, Error>
                    do { outcome = .success(try await op()) } catch { outcome = .failure(error) }
                    self.finish(with: outcome)
                }
            }
            return .waiting(waiterID)
        }
    }

    func awaitRegisteredWaiter(id waiterID: UUID, abortToken: AbortToken) async throws -> OpenCodeResolvedTarget {
        let cancelAbort = abortToken.onAbortCancellable { [self] in self.cancelWaiter(id: waiterID) }; defer { cancelAbort() }
        if abortToken.isAborted || Task.isCancelled { cancelWaiter(id: waiterID) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (resumeNow, taskToCancel) = stateLock.withLock { state -> (Result<OpenCodeResolvedTarget, Error>?, Task<Void, Never>?) in
                    if let finished = state.result {
                        state.activeWaiters.remove(waiterID)
                        let wasCancelled = state.cancelledWaiters.remove(waiterID) != nil || abortToken.isAborted || Task.isCancelled
                        return (wasCancelled ? .failure(ProviderError.cancelled) : finished, nil)
                    }
                    if state.cancelledWaiters.contains(waiterID) || abortToken.isAborted || Task.isCancelled {
                        state.activeWaiters.remove(waiterID)
                        state.cancelledWaiters.insert(waiterID)
                        if !state.activeWaiters.isEmpty {
                            state.cancelledWaiters.remove(waiterID)
                            return (.failure(ProviderError.cancelled), nil)
                        }
                        state.continuations[waiterID] = continuation
                        return (nil, state.task)
                    }
                    state.continuations[waiterID] = continuation
                    return (nil, nil)
                }
                taskToCancel?.cancel()
                if let resumeNow { continuation.resume(with: resumeNow) }
            }
        } onCancel: { self.cancelWaiter(id: waiterID) }
    }

    func awaitResult(abortToken: AbortToken) async throws -> OpenCodeResolvedTarget {
        switch registerWaiterAndStartIfNeeded(abortToken: abortToken) {
        case .cancelled: throw ProviderError.cancelled
        case .immediate(let result):
            if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
            return try result.get()
        case .waiting(let waiterID): return try await awaitRegisteredWaiter(id: waiterID, abortToken: abortToken)
        }
    }

    func cancelAll() {
        let taskToCancel = stateLock.withLock { state -> Task<Void, Never>? in
            guard state.result == nil else { return nil }
            state.cancelledWaiters.formUnion(state.activeWaiters)
            state.cancelledWaiters.formUnion(state.continuations.keys)
            state.activeWaiters.removeAll()
            if !state.started { state.result = .failure(ProviderError.cancelled); return nil }
            return state.task
        }
        taskToCancel?.cancel()
    }

    private func cancelWaiter(id: UUID) {
        let (cont, taskToCancel) = stateLock.withLock { state -> (CheckedContinuation<OpenCodeResolvedTarget, Error>?, Task<Void, Never>?) in
            guard state.result == nil else {
                state.activeWaiters.remove(id)
                state.cancelledWaiters.insert(id)
                return (nil, nil)
            }
            guard state.activeWaiters.remove(id) != nil else { return (nil, nil) }
            state.cancelledWaiters.insert(id)
            if state.activeWaiters.isEmpty { return (nil, state.task) }
            return (state.continuations.removeValue(forKey: id), nil)
        }
        cont?.resume(throwing: ProviderError.cancelled)
        taskToCancel?.cancel()
    }

    private func finish(with outcome: Result<OpenCodeResolvedTarget, Error>) {
        let pending = stateLock.withLock { state -> [(CheckedContinuation<OpenCodeResolvedTarget, Error>, Result<OpenCodeResolvedTarget, Error>)] in
            state.result = outcome; state.task = nil; state.activeWaiters.removeAll()
            let entries = state.continuations.map { id, cont in
                (cont, state.cancelledWaiters.remove(id) != nil ? .failure(ProviderError.cancelled) : outcome)
            }
            state.continuations.removeAll()
            return entries
        }
        for (cont, res) in pending { cont.resume(with: res) }
        onFinishForTesting?()
    }
}
