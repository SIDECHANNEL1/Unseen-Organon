import Foundation
import SkydiveCore

enum CodexAuthRPCWaitOutcome: @unchecked Sendable {
    case response(result: [String: Any]?, error: [String: Any]?)
    case containmentViolation(String)
    case timedOut
    case eof
}

extension CLIRuntimeAuthController {
    func refreshCodexStatus(
        binaryPath: String,
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL
    ) async -> CLIRuntimeAuthSnapshot {
        let proc: any CLILineSubprocess
        let workdir: EphemeralEmptyWorkdirHandle
        switch await spawnContainedAuthSubprocess(
            for: .codexCLI, binaryPath: binaryPath, arguments: CodexAppServerProtocol.buildServerArguments(),
            verification: verification, dirURL: dirURL, launchFailureMessage: "Failed to launch Codex CLI."
        ) {
        case .spawned(let p, let wd): proc = p; workdir = wd
        case .failed(let snap): return snap
        }
        defer { _ = workdir.cleanupNow() }
        do {
            try await proc.writeLine(CodexAppServerProtocol.makeInitializeRequest(id: 1))
            switch await awaitCodexRPCResponse(id: 1, process: proc) {
            case .response(_, let err) where err == nil:
                break
            case .containmentViolation(let reason):
                return await recordRuntimeInvalid(kind: .codexCLI, reason: reason, verification: verification, directoryPath: dirURL.path)
            case .response(_, let err):
                await proc.terminate(graceSeconds: 0.25)
                let msg = (err?["message"] as? String) ?? "Codex CLI initialize returned an error."
                return record(kind: .codexCLI, phase: .error(msg), verification: verification, directoryPath: dirURL.path)
            case .timedOut, .eof:
                await proc.terminate(graceSeconds: 0.25)
                return record(kind: .codexCLI, phase: .error("Codex CLI initialize timed out or failed."), verification: verification, directoryPath: dirURL.path)
            }
            try await proc.writeLine(CodexAppServerProtocol.encodeNotification(method: "initialized"))
            try await proc.writeLine(CodexAppServerProtocol.encodeRequest(id: 2, method: "account/read", params: [:]))
            let accountOutcome = await awaitCodexRPCResponse(id: 2, process: proc)
            await proc.terminate(graceSeconds: 0.25)
            switch accountOutcome {
            case .containmentViolation(let reason):
                return await recordRuntimeInvalid(kind: .codexCLI, reason: reason, verification: verification, directoryPath: dirURL.path)
            case .timedOut, .eof:
                return record(kind: .codexCLI, phase: .error("Codex CLI exited before account/read responded."), verification: verification, directoryPath: dirURL.path)
            case .response(_, let err) where err != nil:
                let msg = (err?["message"] as? String) ?? "Codex CLI account/read returned an error."
                return record(kind: .codexCLI, phase: .error(msg), verification: verification, directoryPath: dirURL.path)
            case .response(let result, _):
                let parsed = CodexAppServerProtocol.parseAccountReadResult(result)
                if let invalidReason = parsed.invalidResponseReason {
                    return record(kind: .codexCLI, phase: .error(invalidReason), verification: verification, directoryPath: dirURL.path)
                }
                if let badType = parsed.unsupportedAccountType {
                    return record(
                        kind: .codexCLI,
                        phase: .error("Unsupported Codex account type '\(badType)'; ChatGPT Subscription sign-in is required."),
                        verification: verification,
                        directoryPath: dirURL.path
                    )
                }
                let phase: CLIRuntimeAuthPhase = parsed.isSignedIn
                    ? .signedIn(accountSummary: parsed.accountSummary)
                    : .signedOut
                return record(kind: .codexCLI, phase: phase, verification: verification, directoryPath: dirURL.path)
            }
        } catch {
            await proc.terminate(graceSeconds: 0.25)
            return record(kind: .codexCLI, phase: .error("Codex CLI status check failed."), verification: verification, directoryPath: dirURL.path)
        }
    }

    func signOutCodex(
        binaryPath: String,
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL
    ) async -> CLIRuntimeAuthSnapshot {
        await stopCodexAuthProcess(cancelMonitor: true)
        let proc: any CLILineSubprocess
        let workdir: EphemeralEmptyWorkdirHandle
        switch await spawnContainedAuthSubprocess(
            for: .codexCLI, binaryPath: binaryPath, arguments: CodexAppServerProtocol.buildServerArguments(),
            verification: verification, dirURL: dirURL, launchFailureMessage: "Failed to launch Codex CLI for sign-out."
        ) {
        case .spawned(let p, let wd): proc = p; workdir = wd
        case .failed(let snap): return snap
        }
        defer { _ = workdir.cleanupNow() }
        do {
            try await proc.writeLine(CodexAppServerProtocol.makeInitializeRequest(id: 1))
            switch await awaitCodexRPCResponse(id: 1, process: proc) {
            case .response(_, let err) where err == nil:
                break
            case .containmentViolation(let reason):
                return await recordRuntimeInvalid(kind: .codexCLI, reason: reason, verification: verification, directoryPath: dirURL.path)
            default:
                await proc.terminate(graceSeconds: 0.25)
                return record(kind: .codexCLI, phase: .error("Codex CLI initialize failed during sign-out."), verification: verification, directoryPath: dirURL.path)
            }
            try await proc.writeLine(CodexAppServerProtocol.encodeNotification(method: "initialized"))
            try await proc.writeLine(CodexAppServerProtocol.makeAccountLogoutRequest(id: 2))
            switch await awaitCodexRPCResponse(id: 2, process: proc) {
            case .containmentViolation(let reason):
                return await recordRuntimeInvalid(kind: .codexCLI, reason: reason, verification: verification, directoryPath: dirURL.path)
            case .timedOut, .eof:
                await proc.terminate(graceSeconds: 0.25)
                return record(kind: .codexCLI, phase: .error("Codex CLI exited before confirming sign-out."), verification: verification, directoryPath: dirURL.path)
            case .response(_, let err) where err != nil:
                await proc.terminate(graceSeconds: 0.25)
                let msg = (err?["message"] as? String) ?? "Codex CLI rejected account/logout."
                return record(kind: .codexCLI, phase: .error(msg), verification: verification, directoryPath: dirURL.path)
            case .response:
                break
            }
        } catch {
            await proc.terminate(graceSeconds: 0.25)
            return record(kind: .codexCLI, phase: .error("Codex sign-out failed."), verification: verification, directoryPath: dirURL.path)
        }
        await proc.terminate(graceSeconds: 0.25)

        let recheck = await refreshCodexStatus(binaryPath: binaryPath, verification: verification, dirURL: dirURL)
        switch recheck.phase {
        case .signedOut:
            clearSignedInSummary(for: .codexCLI)
            await notifyAuthSessionInvalidated(for: .codexCLI)
            return recheck
        case .runtimeInvalid:
            return recheck
        case .signedIn:
            return record(
                kind: .codexCLI,
                phase: .error("Codex CLI is still signed in after logout."),
                verification: verification,
                directoryPath: dirURL.path
            )
        default:
            return record(
                kind: .codexCLI,
                phase: .error("Unable to confirm Codex CLI sign-out status."),
                verification: verification,
                directoryPath: dirURL.path
            )
        }
    }

    func startCodexSignIn(
        binaryPath: String,
        verification: CLIRuntimeBinaryVerification,
        dirURL: URL
    ) async -> CLIRuntimeAuthSnapshot {
        await stopCodexAuthProcess(cancelMonitor: true)
        let proc: any CLILineSubprocess
        let workdir: EphemeralEmptyWorkdirHandle
        switch await spawnContainedAuthSubprocess(
            for: .codexCLI, binaryPath: binaryPath, arguments: CodexAppServerProtocol.buildServerArguments(),
            verification: verification, dirURL: dirURL, launchFailureMessage: "Failed to launch Codex CLI sign-in."
        ) {
        case .spawned(let p, let wd): proc = p; workdir = wd
        case .failed(let snap): return snap
        }
        codexAuthProcess = proc
        codexAuthWorkdir = workdir
        do {
            try await proc.writeLine(CodexAppServerProtocol.makeInitializeRequest(id: 1))
            switch await awaitCodexRPCResponse(id: 1, process: proc) {
            case .response(_, let err) where err == nil:
                break
            case .containmentViolation(let reason):
                await stopCodexAuthProcess(cancelMonitor: false)
                return await recordRuntimeInvalid(kind: .codexCLI, reason: reason, verification: verification, directoryPath: dirURL.path)
            default:
                await stopCodexAuthProcess(cancelMonitor: false)
                return record(kind: .codexCLI, phase: .error("Codex CLI initialize failed."), verification: verification, directoryPath: dirURL.path)
            }
            try await proc.writeLine(CodexAppServerProtocol.encodeNotification(method: "initialized"))
            try await proc.writeLine(
                CodexAppServerProtocol.encodeRequest(id: 2, method: "account/login/start", params: ["type": "chatgpt"])
            )
            let loginOutcome = await awaitCodexRPCResponse(id: 2, process: proc)
            let loginResult: [String: Any]?
            switch loginOutcome {
            case .containmentViolation(let reason):
                await stopCodexAuthProcess(cancelMonitor: false)
                return await recordRuntimeInvalid(kind: .codexCLI, reason: reason, verification: verification, directoryPath: dirURL.path)
            case .timedOut, .eof:
                await stopCodexAuthProcess(cancelMonitor: false)
                return record(kind: .codexCLI, phase: .error("Codex CLI login start failed."), verification: verification, directoryPath: dirURL.path)
            case .response(_, let rpcErr) where rpcErr != nil:
                let msg = (rpcErr?["message"] as? String) ?? "Codex CLI rejected login start."
                await stopCodexAuthProcess(cancelMonitor: false)
                return record(kind: .codexCLI, phase: .error(msg), verification: verification, directoryPath: dirURL.path)
            case .response(let res, _):
                loginResult = res
            }
            let started = CodexAppServerProtocol.parseLoginStartResult(loginResult)
            guard let loginID = started.loginID, !loginID.isEmpty else {
                await stopCodexAuthProcess(cancelMonitor: false)
                return record(
                    kind: .codexCLI,
                    phase: .error("Codex CLI account/login/start did not return a valid loginId."),
                    verification: verification,
                    directoryPath: dirURL.path
                )
            }
            codexLoginID = loginID
            let snap = record(
                kind: .codexCLI,
                phase: .signingIn(
                    verificationURL: started.verificationURL,
                    userCode: started.userCode,
                    instructions: started.instructions ?? "Complete ChatGPT sign-in in your browser."
                ),
                verification: verification,
                directoryPath: dirURL.path
            )
            codexMonitorTask = Task { [weak self] in
                await self?.monitorCodexLogin(
                    process: proc,
                    expectedLoginID: loginID,
                    verification: verification,
                    dirPath: dirURL.path
                )
            }
            return snap
        } catch {
            await stopCodexAuthProcess(cancelMonitor: false)
            return record(kind: .codexCLI, phase: .error("Codex CLI sign-in failed to start."), verification: verification, directoryPath: dirURL.path)
        }
    }

    func cancelCodexSignIn(dirURL: URL) async -> CLIRuntimeAuthSnapshot {
        if let existing = activeCodexCancelTask { return await existing.value }
        let task = Task { [self] in await self.performCancelCodexSignIn(dirURL: dirURL) }
        activeCodexCancelTask = task
        let result = await task.value
        activeCodexCancelTask = nil
        return result
    }

    private func performCancelCodexSignIn(dirURL: URL) async -> CLIRuntimeAuthSnapshot {
        var cancelErrorMessage: String?
        var containmentViolation: String?
        if let proc = codexAuthProcess, proc.isRunning, let loginID = codexLoginID, !loginID.isEmpty {
            do {
                let cancelReq = try CodexAppServerProtocol.encodeRequest(
                    id: 99, method: "account/login/cancel", params: ["loginId": loginID]
                )
                let outcome: CodexAuthRPCWaitOutcome
                if codexMonitorTask != nil {
                    codexCancelRequestID = 99
                    codexCancelOutcomeBuffer = nil
                    try await proc.writeLine(cancelReq)
                    outcome = await waitForCodexCancelOutcome(timeoutSeconds: codexCancelTimeoutSeconds)
                } else {
                    try await proc.writeLine(cancelReq)
                    outcome = await awaitCodexRPCResponseBounded(id: 99, process: proc, timeoutSeconds: codexCancelTimeoutSeconds)
                }
                switch outcome {
                case .containmentViolation(let reason):
                    containmentViolation = reason
                case .timedOut:
                    cancelErrorMessage = "Timed out waiting for Codex CLI account/login/cancel response."
                case .eof:
                    cancelErrorMessage = "Codex CLI exited before confirming sign-in cancellation."
                case .response(_, let err) where err != nil:
                    cancelErrorMessage = (err?["message"] as? String) ?? "Codex CLI rejected account/login/cancel."
                case .response(let result, _):
                    let status = CodexAppServerProtocol.parseCancelLoginStatus(from: result)
                    if status != "canceled" && status != "notFound" {
                        cancelErrorMessage = "Unexpected account/login/cancel status '\(status ?? "missing")'."
                    }
                }
            } catch {
                codexCancelRequestID = nil
                codexCancelOutcomeBuffer = nil
                cancelErrorMessage = "Failed sending account/login/cancel to Codex CLI."
            }
        }
        codexLoginID = nil
        await stopCodexAuthProcess(cancelMonitor: true)

        if let containmentViolation {
            return await recordRuntimeInvalid(
                kind: .codexCLI,
                reason: containmentViolation,
                verification: currentSnapshotVerification(for: .codexCLI),
                directoryPath: dirURL.path
            )
        }
        let refreshed = await refreshStatus(for: .codexCLI)
        if case .runtimeInvalid = refreshed.phase { return refreshed }
        if case .signedIn = refreshed.phase { return refreshed }
        if let cancelErrorMessage {
            return record(
                kind: .codexCLI,
                phase: .error(cancelErrorMessage),
                verification: refreshed.binaryVerification,
                directoryPath: dirURL.path
            )
        }
        return refreshed
    }

    private func monitorCodexLogin(
        process: any CLILineSubprocess,
        expectedLoginID: String,
        verification: CLIRuntimeBinaryVerification,
        dirPath: String
    ) async {
        while !Task.isCancelled, let line = await process.nextLine() {
            let msg = CodexAppServerProtocol.parseIncomingLine(line)
            if let violation = CodexAppServerProtocol.forbiddenToolReason(for: msg) {
                codexMonitorTask = nil
                codexLoginID = nil
                await process.killImmediately()
                deliverCodexCancelOutcome(.containmentViolation(violation))
                await stopCodexAuthProcess(cancelMonitor: false)
                _ = await recordRuntimeInvalid(kind: .codexCLI, reason: violation, verification: verification, directoryPath: dirPath)
                return
            }
            if case .response(let id, let result, let error) = msg, id == codexCancelRequestID {
                codexMonitorTask = nil
                deliverCodexCancelOutcome(.response(result: result, error: error))
                return
            }
            if case .notification(let method, let params) = msg, method == "account/login/completed" {
                let done = CodexAppServerProtocol.parseLoginCompletedNotification(params)
                guard let completedID = done.loginID,
                      !completedID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      completedID == expectedLoginID else {
                    continue
                }
                codexMonitorTask = nil
                codexLoginID = nil
                deliverCodexCancelOutcome(.eof)
                await stopCodexAuthProcess(cancelMonitor: false)
                if done.success {
                    recordSignedInSummary("ChatGPT Subscription", for: .codexCLI)
                    _ = record(kind: .codexCLI, phase: .signedIn(accountSummary: "ChatGPT Subscription"), verification: verification, directoryPath: dirPath)
                    await notifyAuthSessionInvalidated(for: .codexCLI)
                } else {
                    _ = record(kind: .codexCLI, phase: .error(done.errorMessage ?? "Codex CLI sign-in did not complete."), verification: verification, directoryPath: dirPath)
                }
                return
            }
        }
        if Task.isCancelled { return }
        codexMonitorTask = nil
        codexLoginID = nil
        if codexCancelRequestID != nil {
            deliverCodexCancelOutcome(.eof)
            return
        }
        await stopCodexAuthProcess(cancelMonitor: false)
        _ = record(
            kind: .codexCLI,
            phase: .error("Codex CLI exited before sign-in completed."),
            verification: verification,
            directoryPath: dirPath
        )
    }

    private func deliverCodexCancelOutcome(_ outcome: CodexAuthRPCWaitOutcome) {
        if !codexCancelContinuations.isEmpty {
            let waiters = codexCancelContinuations
            codexCancelContinuations = []
            codexCancelRequestID = nil
            codexCancelOutcomeBuffer = nil
            for continuation in waiters { continuation.resume(returning: outcome) }
        } else if codexCancelRequestID != nil {
            codexCancelOutcomeBuffer = outcome
            codexCancelRequestID = nil
        }
    }

    private func waitForCodexCancelOutcome(timeoutSeconds: TimeInterval) async -> CodexAuthRPCWaitOutcome {
        if let buffered = codexCancelOutcomeBuffer {
            codexCancelOutcomeBuffer = nil
            codexCancelRequestID = nil
            return buffered
        }
        let timeoutMs = max(1, Int((timeoutSeconds * 1000.0).rounded()))
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            if Task.isCancelled { return }
            await self?.deliverCodexCancelOutcome(.timedOut)
        }
        let outcome = await withCheckedContinuation { continuation in
            codexCancelContinuations.append(continuation)
        }
        timer.cancel()
        return outcome
    }

    func stopCodexAuthProcess(cancelMonitor: Bool) async {
        deliverCodexCancelOutcome(.eof)
        if cancelMonitor {
            let monitor = codexMonitorTask
            codexMonitorTask = nil
            monitor?.cancel()
            await monitor?.value
        }
        codexLoginID = nil
        let proc = codexAuthProcess
        codexAuthProcess = nil
        let workdir = codexAuthWorkdir
        codexAuthWorkdir = nil
        if let proc {
            await proc.terminate(graceSeconds: 0.25)
        }
        _ = workdir?.cleanupNow()
    }

    private func awaitCodexRPCResponseBounded(
        id expectedID: Int,
        process: any CLILineSubprocess,
        timeoutSeconds: TimeInterval
    ) async -> CodexAuthRPCWaitOutcome {
        let timeoutMs = max(1, Int((timeoutSeconds * 1000.0).rounded()))
        return await withTaskGroup(of: CodexAuthRPCWaitOutcome.self) { group in
            group.addTask { await self.awaitCodexRPCResponse(id: expectedID, process: process) }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                return .timedOut
            }
            let first = await group.next() ?? .eof
            group.cancelAll()
            return first
        }
    }

    func awaitCodexRPCResponse(
        id expectedID: Int,
        process: any CLILineSubprocess
    ) async -> CodexAuthRPCWaitOutcome {
        while let line = await process.nextLine() {
            let msg = CodexAppServerProtocol.parseIncomingLine(line)
            if let violation = CodexAppServerProtocol.forbiddenToolReason(for: msg) {
                await process.killImmediately()
                return .containmentViolation(violation)
            }
            if case .response(let id, let result, let error) = msg, id == expectedID {
                return .response(result: result, error: error)
            }
        }
        return .eof
    }
}
