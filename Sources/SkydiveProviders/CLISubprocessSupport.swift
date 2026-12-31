import Darwin
import Foundation
import Security
import SkydiveCore

public enum CLISubprocessError: Error, LocalizedError, Sendable, Equatable {
    case invalidPath(String)
    case symbolicLinkRejected(String)
    case notADirectory(String)
    case unsafeOwnership(expectedUID: UInt32, actualUID: UInt32)
    case unsafePermissions(path: String, posixMode: UInt16)
    case ioFailure(String)
    case launchFailed(String)
    case processClosed

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let detail):
            return "Invalid CLI runtime path: \(detail)"
        case .symbolicLinkRejected(let path):
            return "Refusing symbolic link at CLI runtime path: \(path)"
        case .notADirectory(let path):
            return "Expected directory at CLI runtime path: \(path)"
        case .unsafeOwnership(let expectedUID, let actualUID):
            return "CLI runtime path owner UID \(actualUID) does not match process UID \(expectedUID)."
        case .unsafePermissions(let path, let posixMode):
            return String(format: "CLI runtime path '%@' has unsafe mode 0%03o (expected 0700).", path, posixMode)
        case .ioFailure(let detail):
            return "CLI runtime I/O failure: \(detail)"
        case .launchFailed(let detail):
            return "Failed to launch CLI runtime subprocess: \(detail)"
        case .processClosed:
            return "CLI runtime subprocess pipe is closed."
        }
    }
}

public struct CLIRuntimeExpectedIdentity: Sendable, Equatable {
    public let teamIdentifier: String
    public let signingIdentifier: String

    public init(teamIdentifier: String, signingIdentifier: String) {
        self.teamIdentifier = teamIdentifier
        self.signingIdentifier = signingIdentifier
    }

    public static func expected(for kind: CLIRuntimeKind) -> CLIRuntimeExpectedIdentity {
        switch kind {
        case .codexCLI:
            return CLIRuntimeExpectedIdentity(teamIdentifier: "2DC432GLL2", signingIdentifier: "codex")
        case .claudeCodeCLI:
            return CLIRuntimeExpectedIdentity(teamIdentifier: "Q6L2SF6YDW", signingIdentifier: "com.anthropic.claude-code")
        }
    }
}

public protocol CLIBinaryVerifying: Sendable {
    func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification
    func verifyRunningProcess(pid: pid_t, kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification
}

public extension CLIBinaryVerifying {
    /// Default fallback solely for non-production test doubles; `CLIBinarySignatureVerifier` overrides
    /// this with live `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` PID enforcement.
    func verifyRunningProcess(pid: pid_t, kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification {
        verify(kind: kind, explicitPath: nil)
    }
}

public enum CLIVerifiedLaunchResult: Sendable {
    case launched(process: any CLILineSubprocess, liveVerification: CLIRuntimeBinaryVerification)
    case verificationFailed(CLIRuntimeBinaryVerification)
    case launchFailed(String)
}

/// Launches `configuration` and verifies the live child PID's Developer ID code signature before
/// returning so callers never write JSON-RPC, stream-json, or ROI bytes to a swapped executable.
public func launchAndVerifyCLISubprocess(
    kind: CLIRuntimeKind,
    configuration: CLISubprocessLaunchConfiguration,
    launcher: any CLISubprocessLaunching,
    binaryVerifier: any CLIBinaryVerifying
) async -> CLIVerifiedLaunchResult {
    let process: any CLILineSubprocess
    do {
        process = try launcher.launch(configuration)
    } catch {
        return .launchFailed(String(describing: error))
    }
    let pid = process.processIdentifier ?? 0
    let live = binaryVerifier.verifyRunningProcess(pid: pid, kind: kind)
    guard live.isValidOfficialSignature else {
        await process.killImmediately()
        return .verificationFailed(live)
    }
    return .launched(process: process, liveVerification: live)
}

public func launchVerifiedCLISubprocess(
    kind: CLIRuntimeKind,
    configuration: CLISubprocessLaunchConfiguration,
    launcher: any CLISubprocessLaunching,
    binaryVerifier: any CLIBinaryVerifying
) async throws -> (process: any CLILineSubprocess, liveVerification: CLIRuntimeBinaryVerification) {
    switch await launchAndVerifyCLISubprocess(
        kind: kind,
        configuration: configuration,
        launcher: launcher,
        binaryVerifier: binaryVerifier
    ) {
    case .launched(let process, let liveVerification):
        return (process, liveVerification)
    case .verificationFailed, .launchFailed:
        throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
    }
}

public struct CLIBinaryResolver: Sendable {
    public static func resolveExecutablePath(
        for kind: CLIRuntimeKind,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let executableName = (kind == .codexCLI) ? "codex" : "claude"
        let searchDirs = candidateSearchDirectories(environment: environment, homeDirectory: homeDirectory)
        let fm = FileManager.default
        for dir in searchDirs {
            let candidate = dir.appendingPathComponent(executableName, isDirectory: false).path
            guard fm.isExecutableFile(atPath: candidate) else { continue }
            if let resolved = resolveNativeBinary(for: kind, startingAt: candidate) {
                return resolved
            }
        }
        return nil
    }

    public static func resolveNativeBinary(for kind: CLIRuntimeKind, startingAt path: String) -> String? {
        let realPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let fm = FileManager.default
        guard fm.fileExists(atPath: realPath) else { return nil }
        switch kind {
        case .claudeCodeCLI:
            return fm.isExecutableFile(atPath: realPath) ? realPath : nil
        case .codexCLI:
            if !realPath.hasSuffix(".js") && !isScriptFile(atPath: realPath) {
                return fm.isExecutableFile(atPath: realPath) ? realPath : nil
            }
            let scriptURL = URL(fileURLWithPath: realPath)
            let packageRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
            let relativeCandidates = [
                "node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex",
                "../codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex",
                "vendor/aarch64-apple-darwin/bin/codex",
                "vendor/aarch64-apple-darwin/codex/codex"
            ]
            for rel in relativeCandidates {
                let candidateURL = packageRoot.appendingPathComponent(rel).standardizedFileURL
                let candidateReal = candidateURL.resolvingSymlinksInPath().path
                if fm.isExecutableFile(atPath: candidateReal), !isScriptFile(atPath: candidateReal) {
                    return candidateReal
                }
            }
            return nil
        }
    }

    private static func candidateSearchDirectories(
        environment: [String: String],
        homeDirectory: URL
    ) -> [URL] {
        var dirs: [URL] = []
        var seen: Set<String> = []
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
        appendUnique(URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true))
        appendUnique(URL(fileURLWithPath: "/usr/local/bin", isDirectory: true))
        appendUnique(homeDirectory.appendingPathComponent(".local/share/mise/shims", isDirectory: true))
        let miseNodeRoot = homeDirectory.appendingPathComponent(".local/share/mise/installs/node", isDirectory: true)
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: miseNodeRoot.path) {
            for version in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
                appendUnique(miseNodeRoot.appendingPathComponent("\(version)/bin", isDirectory: true))
            }
        }
        appendUnique(URL(fileURLWithPath: "/usr/bin", isDirectory: true))
        return dirs
    }

    private static func isScriptFile(atPath path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var bytes: [UInt8] = [0, 0]
        let n = Darwin.read(fd, &bytes, 2)
        return n == 2 && bytes[0] == 0x23 && bytes[1] == 0x21
    }
}

public struct CLIBinarySignatureVerifier: CLIBinaryVerifying, Sendable {
    private static let adHocSignatureFlag: UInt32 = 0x0002

    public init() {}

    public static func developerIDRequirementString(teamIdentifier: String, signingIdentifier: String) -> String {
        let escapedID = escapeRequirementLiteral(signingIdentifier)
        let escapedTeam = escapeRequirementLiteral(teamIdentifier)
        return "anchor apple generic and identifier \"\(escapedID)\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(escapedTeam)\""
    }

    public func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification {
        let expected = CLIRuntimeExpectedIdentity.expected(for: kind)
        let candidatePath: String?
        if let explicitPath, !explicitPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidatePath = CLIBinaryResolver.resolveNativeBinary(for: kind, startingAt: explicitPath)
                ?? URL(fileURLWithPath: explicitPath).resolvingSymlinksInPath().path
        } else {
            candidatePath = CLIBinaryResolver.resolveExecutablePath(for: kind)
        }
        guard let resolvedPath = candidatePath else {
            return CLIRuntimeBinaryVerification(
                isValidOfficialSignature: false,
                diagnosticMessage: "Official \(kind.displayName) native binary was not found on this Mac."
            )
        }
        return verifyExecutable(
            atPath: resolvedPath,
            expectedTeamID: expected.teamIdentifier,
            expectedIdentifier: expected.signingIdentifier
        )
    }

    public func verifyRunningProcess(pid: pid_t, kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification {
        let expected = CLIRuntimeExpectedIdentity.expected(for: kind)
        return verifyRunningProcess(
            pid: pid,
            expectedTeamID: expected.teamIdentifier,
            expectedIdentifier: expected.signingIdentifier
        )
    }

    public func verifyRunningProcess(
        pid: pid_t,
        expectedTeamID: String,
        expectedIdentifier: String
    ) -> CLIRuntimeBinaryVerification {
        guard pid > 0 else {
            return CLIRuntimeBinaryVerification(
                isValidOfficialSignature: false,
                diagnosticMessage: "Invalid running CLI subprocess PID (\(pid))."
            )
        }
        var guestCode: SecCode?
        let attributes: CFDictionary = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        let guestStatus = SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &guestCode)
        guard guestStatus == errSecSuccess, let guest = guestCode else {
            return CLIRuntimeBinaryVerification(
                isValidOfficialSignature: false,
                diagnosticMessage: "Failed to inspect running CLI process PID \(pid) (OSStatus \(guestStatus))."
            )
        }
        let requirement: SecRequirement
        switch createDeveloperIDRequirement(teamIdentifier: expectedTeamID, signingIdentifier: expectedIdentifier) {
        case .success(let req):
            requirement = req
        case .failure(let status):
            return CLIRuntimeBinaryVerification(
                isValidOfficialSignature: false,
                diagnosticMessage: "Failed to build Developer ID SecRequirement (OSStatus \(status))."
            )
        }
        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(guest, SecCSFlags(), &staticCode)
        var resolvedPath: String?
        if staticStatus == errSecSuccess, let sc = staticCode {
            var pathCF: CFURL?
            if SecCodeCopyPath(sc, SecCSFlags(), &pathCF) == errSecSuccess, let url = pathCF as URL? {
                resolvedPath = url.path
            }
        }
        let validStatus = SecCodeCheckValidity(guest, SecCSFlags(), requirement)
        let metadata = staticCode.flatMap { copySigningInfo(from: $0) }
        let teamID = metadata?[kSecCodeInfoTeamIdentifier as String] as? String
        let signingID = metadata?[kSecCodeInfoIdentifier as String] as? String
        guard validStatus == errSecSuccess else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: resolvedPath,
                teamIdentifier: teamID,
                signingIdentifier: signingID,
                isValidOfficialSignature: false,
                diagnosticMessage: "Running process PID \(pid) failed Developer ID SecRequirement check (OSStatus \(validStatus))."
            )
        }
        guard staticStatus == errSecSuccess, let sc = staticCode else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: resolvedPath,
                teamIdentifier: teamID,
                signingIdentifier: signingID,
                isValidOfficialSignature: false,
                diagnosticMessage: "Unable to resolve static code for running PID \(pid) (OSStatus \(staticStatus))."
            )
        }
        return validateSigningMetadata(
            staticCode: sc,
            resolvedPath: resolvedPath,
            expectedTeamID: expectedTeamID,
            expectedIdentifier: expectedIdentifier
        )
    }

    public func verifyExecutable(
        atPath path: String,
        expectedTeamID: String,
        expectedIdentifier: String
    ) -> CLIRuntimeBinaryVerification {
        let standardizedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var st = Darwin.stat()
        guard Darwin.lstat(standardizedPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: standardizedPath,
                isValidOfficialSignature: false,
                diagnosticMessage: "CLI executable path does not exist or is not a regular file."
            )
        }
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(
            URL(fileURLWithPath: standardizedPath) as CFURL, SecCSFlags(), &staticCode
        )
        guard createStatus == errSecSuccess, let code = staticCode else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: standardizedPath,
                isValidOfficialSignature: false,
                diagnosticMessage: "Code signature inspection failed (OSStatus \(createStatus))."
            )
        }
        let requirement: SecRequirement
        switch createDeveloperIDRequirement(teamIdentifier: expectedTeamID, signingIdentifier: expectedIdentifier) {
        case .success(let req):
            requirement = req
        case .failure(let status):
            return CLIRuntimeBinaryVerification(
                resolvedPath: standardizedPath,
                isValidOfficialSignature: false,
                diagnosticMessage: "Failed to build Developer ID SecRequirement (OSStatus \(status))."
            )
        }
        let validStatus = SecStaticCodeCheckValidity(code, SecCSFlags(), requirement)
        let metadata = copySigningInfo(from: code)
        let teamID = metadata?[kSecCodeInfoTeamIdentifier as String] as? String
        let signingID = metadata?[kSecCodeInfoIdentifier as String] as? String
        guard validStatus == errSecSuccess else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: standardizedPath,
                teamIdentifier: teamID,
                signingIdentifier: signingID,
                isValidOfficialSignature: false,
                diagnosticMessage: "Binary failed Developer ID SecRequirement check (OSStatus \(validStatus))."
            )
        }
        return validateSigningMetadata(
            staticCode: code,
            resolvedPath: standardizedPath,
            expectedTeamID: expectedTeamID,
            expectedIdentifier: expectedIdentifier
        )
    }

    private enum RequirementCreationResult {
        case success(SecRequirement)
        case failure(OSStatus)
    }

    private func createDeveloperIDRequirement(
        teamIdentifier: String,
        signingIdentifier: String
    ) -> RequirementCreationResult {
        let reqString = Self.developerIDRequirementString(
            teamIdentifier: teamIdentifier,
            signingIdentifier: signingIdentifier
        )
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(reqString as CFString, SecCSFlags(), &requirement)
        guard status == errSecSuccess, let requirement else {
            return .failure(status)
        }
        return .success(requirement)
    }

    private func copySigningInfo(from code: SecStaticCode) -> [String: Any]? {
        var infoCF: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        guard status == errSecSuccess else { return nil }
        return infoCF as? [String: Any]
    }

    private func validateSigningMetadata(
        staticCode: SecStaticCode,
        resolvedPath: String?,
        expectedTeamID: String,
        expectedIdentifier: String
    ) -> CLIRuntimeBinaryVerification {
        guard let info = copySigningInfo(from: staticCode) else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: resolvedPath,
                isValidOfficialSignature: false,
                diagnosticMessage: "Unable to read signing metadata."
            )
        }
        let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let signingID = info[kSecCodeInfoIdentifier as String] as? String
        if (flags & Self.adHocSignatureFlag) != 0 {
            return CLIRuntimeBinaryVerification(
                resolvedPath: resolvedPath, teamIdentifier: teamID, signingIdentifier: signingID,
                isValidOfficialSignature: false, diagnosticMessage: "Ad-hoc signed binaries are rejected."
            )
        }
        let certs = info[kSecCodeInfoCertificates as String] as? [Any] ?? []
        guard !certs.isEmpty else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: resolvedPath, teamIdentifier: teamID, signingIdentifier: signingID,
                isValidOfficialSignature: false, diagnosticMessage: "Binary has no Developer ID certificate chain."
            )
        }
        guard let teamID, teamID == expectedTeamID else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: resolvedPath, teamIdentifier: teamID, signingIdentifier: signingID,
                isValidOfficialSignature: false,
                diagnosticMessage: "TeamIdentifier '\(teamID ?? "none")' does not match expected '\(expectedTeamID)'."
            )
        }
        guard let signingID, signingID == expectedIdentifier else {
            return CLIRuntimeBinaryVerification(
                resolvedPath: resolvedPath, teamIdentifier: teamID, signingIdentifier: signingID,
                isValidOfficialSignature: false,
                diagnosticMessage: "Signing identifier '\(signingID ?? "none")' does not match expected '\(expectedIdentifier)'."
            )
        }
        return CLIRuntimeBinaryVerification(
            resolvedPath: resolvedPath, teamIdentifier: teamID, signingIdentifier: signingID,
            isValidOfficialSignature: true, diagnosticMessage: nil
        )
    }

    private static func escapeRequirementLiteral(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
