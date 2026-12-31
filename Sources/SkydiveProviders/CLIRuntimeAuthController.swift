import Foundation
import os
import SkydiveCore

public final class CLIRuntimeSessionRegistry: Sendable {
    public static let shared = CLIRuntimeSessionRegistry()
    private struct Entry: Sendable {
        let kind: CLIRuntimeKind
        let invalidate: @Sendable () async -> Void
    }
    private let entries = OSAllocatedUnfairLock<[UUID: Entry]>(initialState: [:])

    public init() {}

    public func register(
        kind: CLIRuntimeKind,
        invalidate: @escaping @Sendable () async -> Void
    ) -> UUID {
        let token = UUID()
        entries.withLock { $0[token] = Entry(kind: kind, invalidate: invalidate) }
        return token
    }

    public func unregister(token: UUID) {
        entries.withLock { _ = $0.removeValue(forKey: token) }
    }

    public func invalidateSessions(for kind: CLIRuntimeKind) async {
        let targets = entries.withLock { dict in
            dict.values.filter { $0.kind == kind }.map(\.invalidate)
        }
        for invalidate in targets { await invalidate() }
    }
}

enum AuthSubprocessSpawnOutcome {
    case spawned(process: any CLILineSubprocess, workdir: EphemeralEmptyWorkdirHandle)
    case failed(CLIRuntimeAuthSnapshot)
}

public actor CLIRuntimeAuthController: CLIRuntimeAuthControlling {
    let binaryVerifier: any CLIBinaryVerifying
    let launcher: any CLISubprocessLaunching
    let directories: CLIIsolatedRuntimeDirectories
    let explicitBinaryPaths: [CLIRuntimeKind: String]
    let hostEnvironment: [String: String]
    let sessionRegistry: CLIRuntimeSessionRegistry
    let codexCancelTimeoutSeconds: TimeInterval
    private let now: @Sendable () -> Date

    var onAuthSessionInvalidated: (@Sendable (CLIRuntimeKind) async -> Void)?
    private var snapshots: [CLIRuntimeKind: CLIRuntimeAuthSnapshot] = [:]
    private var lastSignedInSummaryByKind: [CLIRuntimeKind: String] = [:]
    var codexAuthProcess: (any CLILineSubprocess)?
    var codexAuthWorkdir: EphemeralEmptyWorkdirHandle?
    var codexLoginID: String?
    var codexMonitorTask: Task<Void, Never>?
    var codexCancelRequestID: Int?
    var codexCancelOutcomeBuffer: CodexAuthRPCWaitOutcome?
    var codexCancelContinuations: [CheckedContinuation<CodexAuthRPCWaitOutcome, Never>] = []
    var activeCodexCancelTask: Task<CLIRuntimeAuthSnapshot, Never>?
    private var claudeLoginProcess: (any CLILineSubprocess)?
    private var claudeLoginWorkdir: EphemeralEmptyWorkdirHandle?
    private var claudeMonitorTask: Task<Void, Never>?

    public init(
        binaryVerifier: any CLIBinaryVerifying = CLIBinarySignatureVerifier(),
        launcher: any CLISubprocessLaunching = FoundationCLISubprocessLauncher(),
        directories: CLIIsolatedRuntimeDirectories = .default,
        explicitBinaryPaths: [CLIRuntimeKind: String] = [:],
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        onAuthSessionInvalidated: (@Sendable (CLIRuntimeKind) async -> Void)? = nil,
        sessionRegistry: CLIRuntimeSessionRegistry = .shared,
        codexCancelTimeoutSeconds: TimeInterval = 2.0,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.binaryVerifier = binaryVerifier
        self.launcher = launcher
        self.directories = directories
        self.explicitBinaryPaths = explicitBinaryPaths
        self.hostEnvironment = hostEnvironment
        self.onAuthSessionInvalidated = onAuthSessionInvalidated
        self.sessionRegistry = sessionRegistry
        self.codexCancelTimeoutSeconds = max(0.05, codexCancelTimeoutSeconds)
        self.now = now
    }

    func notifyAuthSessionInvalidated(for kind: CLIRuntimeKind) async {
        await sessionRegistry.invalidateSessions(for: kind)
        await onAuthSessionInvalidated?(kind)
    }

    func recordSignedInSummary(_ summary: String, for kind: CLIRuntimeKind) {
        lastSignedInSummaryByKind[kind] = summary
    }

    func clearSignedInSummary(for kind: CLIRuntimeKind) {
        lastSignedInSummaryByKind.removeValue(forKey: kind)
    }

    @discardableResult
    func recordRuntimeInvalid(
        kind: CLIRuntimeKind,
        reason: String,
        verification: CLIRuntimeBinaryVerification?,
        directoryPath: String
    ) async -> CLIRuntimeAuthSnapshot {
        let snap = record(kind: kind, phase: .runtimeInvalid(reason: reason), verification: verification, directoryPath: directoryPath)
        if lastSignedInSummaryByKind.removeValue(forKey: kind) != nil {
            await notifyAuthSessionInvalidated(for: kind)
        }
        return snap
    }

    public func setAuthSessionInvalidatedHandler(_ handler: (@Sendable (CLIRuntimeKind) async -> Void)?) {
        self.onAuthSessionInvalidated = handler
    }

    public func snapshot(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        if let existing = snapshots[kind] {
            return existing
        }
        return CLIRuntimeAuthSnapshot(
            kind: kind,
            phase: .unknown,
            binaryVerification: nil,
            isolatedRuntimeDirectoryPath: directories.runtimeDirectory(for: kind).path,
            lastCheckedAt: nil
        )
    }

    public func refreshStatus(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        let dirURL = directories.runtimeDirectory(for: kind)
        guard let (binaryPath, verification) = await verifyRuntimeAndDirectories(for: kind, dirURL: dirURL) else {
            return snapshots[kind] ?? CLIRuntimeAuthSnapshot(kind: kind, phase: .unknown, isolatedRuntimeDirectoryPath: dirURL.path)
        }
        let refreshed: CLIRuntimeAuthSnapshot
        switch kind {
        case .codexCLI:
            refreshed = await refreshCodexStatus(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        case .claudeCodeCLI:
            refreshed = await refreshClaudeStatus(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        }
        switch refreshed.phase {
        case .signedIn(let newSummary):
            if let oldSummary = lastSignedInSummaryByKind[kind], oldSummary != newSummary {
                await notifyAuthSessionInvalidated(for: kind)
            }
            lastSignedInSummaryByKind[kind] = newSummary
        case .signedOut, .runtimeInvalid:
            if lastSignedInSummaryByKind.removeValue(forKey: kind) != nil {
                await notifyAuthSessionInvalidated(for: kind)
            }
        default:
            break
        }
        return refreshed
    }

    public func startSignIn(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        let dirURL = directories.runtimeDirectory(for: kind)
        guard let (binaryPath, verification) = await verifyRuntimeAndDirectories(for: kind, dirURL: dirURL) else {
            return snapshots[kind] ?? CLIRuntimeAuthSnapshot(kind: kind, phase: .unknown, isolatedRuntimeDirectoryPath: dirURL.path)
        }
        switch kind {
        case .codexCLI:
            return await startCodexSignIn(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        case .claudeCodeCLI:
            return await startClaudeSignIn(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        }
    }

    public func cancelSignIn(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        let dirURL = directories.runtimeDirectory(for: kind)
        switch kind {
        case .codexCLI:
            return await cancelCodexSignIn(dirURL: dirURL)
        case .claudeCodeCLI:
            let monitor = claudeMonitorTask
            claudeMonitorTask = nil
            monitor?.cancel()
            await monitor?.value
            await stopClaudeLoginProcess()
            let verification = binaryVerifier.verify(kind: .claudeCodeCLI, explicitPath: explicitBinaryPaths[.claudeCodeCLI])
            if verification.isValidOfficialSignature {
                return await refreshStatus(for: .claudeCodeCLI)
            }
            return await recordRuntimeInvalid(
                kind: .claudeCodeCLI,
                reason: verification.diagnosticMessage ?? "Official CLI signature invalid.",
                verification: verification,
                directoryPath: dirURL.path
            )
        }
    }

    public func signOut(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot {
        let dirURL = directories.runtimeDirectory(for: kind)
        guard let (binaryPath, verification) = await verifyRuntimeAndDirectories(for: kind, dirURL: dirURL) else {
            return snapshots[kind] ?? CLIRuntimeAuthSnapshot(kind: kind, phase: .unknown, isolatedRuntimeDirectoryPath: dirURL.path)
        }
        switch kind {
        case .codexCLI:
            return await signOutCodex(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        case .claudeCodeCLI:
            return await signOutClaude(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        }
    }

    // MARK: - Claude Auth Helpers

    private func refreshClaudeStatus(
        binaryPath: String,
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL
    ) async -> CLIRuntimeAuthSnapshot {
        let proc: any CLILineSubprocess
        let workdir: EphemeralEmptyWorkdirHandle
        switch await spawnContainedAuthSubprocess(
            for: .claudeCodeCLI, binaryPath: binaryPath, arguments: ["auth", "status"],
            verification: verification, dirURL: dirURL, launchFailureMessage: "Failed to launch Claude Code CLI."
        ) {
        case .spawned(let p, let wd): proc = p; workdir = wd
        case .failed(let snap): return snap
        }
        defer { _ = workdir.cleanupNow() }
        var lines: [String] = []
        while let line = await proc.nextLine() { lines.append(line) }
        let exitCode = await proc.waitForExit()
        let outcome = ClaudeCodeStreamProtocol.parseAuthStatusJSON(
            stdout: lines.joined(separator: "\n"), stderr: proc.stderrSnapshot(), exitCode: exitCode
        )
        let phase: CLIRuntimeAuthPhase
        switch outcome {
        case .signedIn(let summary): phase = .signedIn(accountSummary: summary)
        case .signedOut: phase = .signedOut
        case .invalid(let detail): phase = .error(detail)
        }
        return record(kind: .claudeCodeCLI, phase: phase, verification: verification, directoryPath: dirURL.path)
    }

    private func signOutClaude(
        binaryPath: String,
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL
    ) async -> CLIRuntimeAuthSnapshot {
        let monitor = claudeMonitorTask
        claudeMonitorTask = nil
        monitor?.cancel()
        await monitor?.value
        await stopClaudeLoginProcess()

        let proc: any CLILineSubprocess
        let workdir: EphemeralEmptyWorkdirHandle
        switch await spawnContainedAuthSubprocess(
            for: .claudeCodeCLI, binaryPath: binaryPath, arguments: ["auth", "logout"],
            verification: verification, dirURL: dirURL, launchFailureMessage: "Failed to launch Claude Code CLI for sign-out."
        ) {
        case .spawned(let p, let wd): proc = p; workdir = wd
        case .failed(let snap): return snap
        }
        defer { _ = workdir.cleanupNow() }
        while await proc.nextLine() != nil {}
        let exitCode = await proc.waitForExit()
        guard exitCode == 0 else {
            let err = proc.stderrSnapshot().trimmingCharacters(in: .whitespacesAndNewlines)
            return record(
                kind: .claudeCodeCLI,
                phase: .error(err.isEmpty ? "Claude Code CLI sign-out exited with code \(exitCode)." : err),
                verification: verification,
                directoryPath: dirURL.path
            )
        }
        let recheck = await refreshClaudeStatus(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        switch recheck.phase {
        case .signedOut:
            clearSignedInSummary(for: .claudeCodeCLI)
            await notifyAuthSessionInvalidated(for: .claudeCodeCLI)
            return recheck
        case .runtimeInvalid:
            if lastSignedInSummaryByKind.removeValue(forKey: .claudeCodeCLI) != nil {
                await notifyAuthSessionInvalidated(for: .claudeCodeCLI)
            }
            return recheck
        case .signedIn:
            return record(
                kind: .claudeCodeCLI,
                phase: .error("Claude Code CLI is still signed in after logout."),
                verification: verification,
                directoryPath: dirURL.path
            )
        default:
            return record(
                kind: .claudeCodeCLI,
                phase: .error("Unable to confirm Claude Code CLI sign-out status."),
                verification: verification,
                directoryPath: dirURL.path
            )
        }
    }

    private func startClaudeSignIn(
        binaryPath: String,
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL
    ) async -> CLIRuntimeAuthSnapshot {
        let monitor = claudeMonitorTask
        claudeMonitorTask = nil
        monitor?.cancel()
        await monitor?.value
        await stopClaudeLoginProcess()

        let proc: any CLILineSubprocess
        let workdir: EphemeralEmptyWorkdirHandle
        switch await spawnContainedAuthSubprocess(
            for: .claudeCodeCLI, binaryPath: binaryPath, arguments: ["auth", "login", "--claudeai"],
            verification: verification, dirURL: dirURL, launchFailureMessage: "Failed to launch Claude Code CLI login."
        ) {
        case .spawned(let p, let wd): proc = p; workdir = wd
        case .failed(let snap): return snap
        }
        claudeLoginProcess = proc
        claudeLoginWorkdir = workdir
        let initial = record(
            kind: .claudeCodeCLI,
            phase: .signingIn(
                verificationURL: nil,
                userCode: nil,
                instructions: "Waiting for official Claude Code CLI sign-in URL…"
            ),
            verification: verification,
            directoryPath: dirURL.path
        )
        claudeMonitorTask = Task { [weak self] in
            await self?.monitorClaudeLogin(proc: proc, verification: verification, dirPath: dirURL.path)
        }
        return initial
    }

    private func monitorClaudeLogin(
        proc: any CLILineSubprocess,
        verification: CLIRuntimeBinaryVerification,
        dirPath: String
    ) async {
        var collectedURL: String?
        var collectedCode: String?
        while !Task.isCancelled, let line = await proc.nextLine() {
            let extracted = ClaudeCodeStreamProtocol.extractVerificationURLAndCode(from: line)
            if extracted.url != nil || extracted.code != nil {
                collectedURL = extracted.url ?? collectedURL
                collectedCode = extracted.code ?? collectedCode
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = record(
                    kind: .claudeCodeCLI,
                    phase: .signingIn(
                        verificationURL: collectedURL,
                        userCode: collectedCode,
                        instructions: trimmed.isEmpty ? "Complete Claude sign-in in your browser." : trimmed
                    ),
                    verification: verification,
                    directoryPath: dirPath
                )
            }
        }
        if Task.isCancelled { return }
        let exitCode = await proc.waitForExit()
        claudeMonitorTask = nil
        await stopClaudeLoginProcess()
        if exitCode == 0 {
            recordSignedInSummary("Claude Subscription", for: .claudeCodeCLI)
            _ = record(kind: .claudeCodeCLI, phase: .signedIn(accountSummary: "Claude Subscription"), verification: verification, directoryPath: dirPath)
            await notifyAuthSessionInvalidated(for: .claudeCodeCLI)
        } else {
            let err = proc.stderrSnapshot().trimmingCharacters(in: .whitespacesAndNewlines)
            _ = record(kind: .claudeCodeCLI, phase: .error(err.isEmpty ? "Claude Code sign-in exited with code \(exitCode)." : err), verification: verification, directoryPath: dirPath)
        }
    }

    private func stopClaudeLoginProcess() async {
        let proc = claudeLoginProcess
        claudeLoginProcess = nil
        let workdir = claudeLoginWorkdir
        claudeLoginWorkdir = nil
        if let proc {
            await proc.terminate(graceSeconds: 0.25)
        }
        _ = workdir?.cleanupNow()
    }

    // MARK: - Shared Validation Helpers

    private func verifyRuntimeAndDirectories(
        for kind: CLIRuntimeKind,
        dirURL: URL
    ) async -> (String, CLIRuntimeBinaryVerification)? {
        let verification = binaryVerifier.verify(kind: kind, explicitPath: explicitBinaryPaths[kind])
        guard verification.isValidOfficialSignature, let binaryPath = verification.resolvedPath else {
            _ = await recordRuntimeInvalid(
                kind: kind,
                reason: verification.diagnosticMessage ?? "Official CLI signature invalid.",
                verification: verification,
                directoryPath: dirURL.path
            )
            return nil
        }
        do {
            try directories.ensureIsolatedDirectory(dirURL)
            try directories.ensureIsolatedDirectory(directories.emptyWorkdir)
        } catch {
            _ = await recordRuntimeInvalid(
                kind: kind,
                reason: error.localizedDescription,
                verification: verification,
                directoryPath: dirURL.path
            )
            return nil
        }
        return (binaryPath, verification)
    }

    func spawnContainedAuthSubprocess(
        for kind: CLIRuntimeKind,
        binaryPath: String,
        arguments: [String],
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL,
        launchFailureMessage: String
    ) async -> AuthSubprocessSpawnOutcome {
        do {
            try directories.ensureIsolatedDirectory(dirURL)
            try directories.ensureIsolatedDirectory(directories.emptyWorkdir)
        } catch {
            return .failed(await recordRuntimeInvalid(
                kind: kind,
                reason: error.localizedDescription,
                verification: verification,
                directoryPath: dirURL.path
            ))
        }
        let workdir: EphemeralEmptyWorkdirHandle
        do {
            workdir = try directories.allocateFreshEmptyWorkdir()
        } catch {
            return .failed(await recordRuntimeInvalid(
                kind: kind,
                reason: error.localizedDescription,
                verification: verification,
                directoryPath: dirURL.path
            ))
        }
        let env = CLISubprocessEnvironmentBuilder.build(
            for: kind, isolatedRuntimeDirectory: dirURL, hostEnvironment: hostEnvironment
        )
        let config = CLISubprocessLaunchConfiguration(
            executablePath: binaryPath,
            arguments: arguments,
            workingDirectoryURL: workdir.directoryURL,
            environment: env
        )
        switch await launchAndVerifyCLISubprocess(
            kind: kind,
            configuration: config,
            launcher: launcher,
            binaryVerifier: binaryVerifier
        ) {
        case .launched(let process, _):
            return .spawned(process: process, workdir: workdir)
        case .verificationFailed(let live):
            _ = workdir.cleanupNow()
            return .failed(await recordRuntimeInvalid(
                kind: kind,
                reason: live.diagnosticMessage ?? "Running \(kind.displayName) failed signature verification.",
                verification: live,
                directoryPath: dirURL.path
            ))
        case .launchFailed:
            _ = workdir.cleanupNow()
            return .failed(record(
                kind: kind,
                phase: .error(launchFailureMessage),
                verification: verification,
                directoryPath: dirURL.path
            ))
        }
    }

    func allocateWorkdir(
        for kind: CLIRuntimeKind,
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL
    ) async -> EphemeralEmptyWorkdirHandle? {
        do {
            return try directories.allocateFreshEmptyWorkdir()
        } catch {
            _ = await recordRuntimeInvalid(
                kind: kind,
                reason: error.localizedDescription,
                verification: verification,
                directoryPath: dirURL.path
            )
            return nil
        }
    }

    @discardableResult
    func record(
        kind: CLIRuntimeKind,
        phase: CLIRuntimeAuthPhase,
        verification: CLIRuntimeBinaryVerification?,
        directoryPath: String
    ) -> CLIRuntimeAuthSnapshot {
        let snap = CLIRuntimeAuthSnapshot(
            kind: kind,
            phase: phase,
            binaryVerification: verification,
            isolatedRuntimeDirectoryPath: directoryPath,
            lastCheckedAt: now()
        )
        snapshots[kind] = snap
        return snap
    }

    func currentSnapshotVerification(for kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification? {
        snapshots[kind]?.binaryVerification
    }
}
