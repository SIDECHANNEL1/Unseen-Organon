import Foundation
import os
import SkydiveCore
@testable import SkydiveProviders
import XCTest

private struct InvalidClaudeVerifier: CLIBinaryVerifying, Sendable {
    func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification {
        CLIRuntimeBinaryVerification(isValidOfficialSignature: false, diagnosticMessage: "Bad signature.")
    }
}

private struct ValidClaudeVerifier: CLIBinaryVerifying, Sendable {
    let runningPIDPasses: Bool
    let binaryPath: String?
    init(runningPIDPasses: Bool = true, binaryPath: String? = nil) {
        self.runningPIDPasses = runningPIDPasses
        self.binaryPath = binaryPath
    }

    func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification {
        let expected = CLIRuntimeExpectedIdentity.expected(for: kind)
        let path = binaryPath ?? "/opt/official/\(kind.rawValue)"
        return CLIRuntimeBinaryVerification(
            resolvedPath: path,
            teamIdentifier: expected.teamIdentifier,
            signingIdentifier: expected.signingIdentifier,
            isValidOfficialSignature: true
        )
    }

    func verifyRunningProcess(pid: pid_t, kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification {
        let expected = CLIRuntimeExpectedIdentity.expected(for: kind)
        return CLIRuntimeBinaryVerification(
            resolvedPath: binaryPath ?? "/opt/official/\(kind.rawValue)",
            teamIdentifier: runningPIDPasses ? expected.teamIdentifier : nil,
            signingIdentifier: runningPIDPasses ? expected.signingIdentifier : nil,
            isValidOfficialSignature: runningPIDPasses,
            diagnosticMessage: runningPIDPasses ? nil : "Running PID verification failed."
        )
    }
}

private final class ScriptedClaudeSubprocess: CLILineSubprocess, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let continuation: AsyncStream<String>.Continuation
    let stdoutLines: AsyncStream<String>
    private let exitCode: Int32
    private let onStart: (@Sendable (ScriptedClaudeSubprocess) -> Void)?
    private let onWrite: (@Sendable (String, ScriptedClaudeSubprocess) -> Void)?
    private let onWaitForExit: (@Sendable () async -> Int32)?
    private let onTerminate: (@Sendable () -> Void)?
    private let fakePID: pid_t

    struct State {
        var writtenLines: [String] = []
        var terminated = false
        var killedImmediately = false
        var isRunning = true
    }

    init(
        fakePID: pid_t = 5151,
        exitCode: Int32 = 0,
        immediateLines: [String] = [],
        onStart: (@Sendable (ScriptedClaudeSubprocess) -> Void)? = nil,
        onWrite: (@Sendable (String, ScriptedClaudeSubprocess) -> Void)? = nil,
        onWaitForExit: (@Sendable () async -> Int32)? = nil,
        onTerminate: (@Sendable () -> Void)? = nil
    ) {
        self.fakePID = fakePID
        self.exitCode = exitCode
        self.onStart = onStart
        self.onWrite = onWrite
        self.onWaitForExit = onWaitForExit
        self.onTerminate = onTerminate
        var cap: AsyncStream<String>.Continuation!
        self.stdoutLines = AsyncStream<String> { cap = $0 }
        self.continuation = cap
        for line in immediateLines { cap.yield(line) }
        if onStart == nil && onWrite == nil {
            lock.withLock { $0.isRunning = false }
            cap.finish()
        } else {
            onStart?(self)
        }
    }

    var processIdentifier: pid_t? { fakePID }
    var isRunning: Bool { lock.withLock { $0.isRunning } }
    var writtenLines: [String] { lock.withLock { $0.writtenLines } }
    var wasTerminated: Bool { lock.withLock { $0.terminated } }
    var wasKilledImmediately: Bool { lock.withLock { $0.killedImmediately } }

    func emit(_ line: String) { continuation.yield(line) }
    func finish() {
        lock.withLock { $0.isRunning = false }
        continuation.finish()
    }

    func writeLine(_ line: String) async throws {
        lock.withLock { $0.writtenLines.append(line) }
        onWrite?(line, self)
    }

    func closeStdin() async {}
    func stderrSnapshot() -> String { "" }
    func waitForExit() async -> Int32 {
        if let onWaitForExit { return await onWaitForExit() }
        return exitCode
    }

    func terminate(graceSeconds: TimeInterval) async {
        lock.withLock {
            $0.terminated = true
            $0.isRunning = false
        }
        onTerminate?()
        continuation.finish()
    }

    func killImmediately() async {
        lock.withLock {
            $0.killedImmediately = true
            $0.terminated = true
            $0.isRunning = false
        }
        continuation.finish()
    }
}

private final class ScriptedClaudeLauncher: CLISubprocessLaunching, @unchecked Sendable {
    private let factory: @Sendable (CLISubprocessLaunchConfiguration) -> ScriptedClaudeSubprocess
    private let lock = OSAllocatedUnfairLock<(configs: [CLISubprocessLaunchConfiguration], procs: [ScriptedClaudeSubprocess])>(
        initialState: ([], [])
    )

    init(factory: @escaping @Sendable (CLISubprocessLaunchConfiguration) -> ScriptedClaudeSubprocess) {
        self.factory = factory
    }

    var launchConfigurations: [CLISubprocessLaunchConfiguration] { lock.withLock { $0.configs } }
    var launchedProcesses: [ScriptedClaudeSubprocess] { lock.withLock { $0.procs } }

    func launch(_ configuration: CLISubprocessLaunchConfiguration) throws -> any CLILineSubprocess {
        let proc = factory(configuration)
        lock.withLock {
            $0.configs.append(configuration)
            $0.procs.append(proc)
        }
        return proc
    }
}

final class ClaudeCodeHostBackendTests: XCTestCase {
    private func makeDirs() throws -> (URL, CLIIsolatedRuntimeDirectories) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-claude-tests-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dirs = CLIIsolatedRuntimeDirectories(
            codexRuntimeHome: root.appendingPathComponent("codex-runtime-home", isDirectory: true),
            claudeRuntimeConfig: root.appendingPathComponent("claude-runtime-config", isDirectory: true),
            emptyWorkdir: root.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: root.appendingPathComponent("ephemeral-roi", isDirectory: true)
        )
        return (root, dirs)
    }

    private func makeEndpoint(model: String = "sonnet") -> EndpointConfiguration {
        EndpointConfiguration(preset: .claudeCodeCLI, baseURLString: "", apiStyle: .responses, modelIdentifier: model)
    }

    private static let validInit = #"{"type":"system","subtype":"init","tools":["StructuredOutput"],"mcp_servers":[]}"#
    private static let validResult = #"{"type":"result","is_error":false,"subtype":"success","structured_output":{"mode":"done","replyText":"preflight-ok","annotations":null,"action":null},"usage":{"input_tokens":42}}"#

    func testSignatureRejectionAndExactProvenance() async {
        let (root, dirs) = try! makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let ep = makeEndpoint()
        let backend = ClaudeCodeHostBackend(
            configuration: ep,
            binaryVerifier: InvalidClaudeVerifier(),
            launcher: ScriptedClaudeLauncher { _ in ScriptedClaudeSubprocess() },
            directories: dirs
        )
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(backend.id, .claudeCodeCLI(endpointID: ep.id))
        XCTAssertEqual(backend.latencyClass, .classCOfficialCLIRuntime)

        let badge = await backend.provenance(activeCustomRuleCount: 2, imageAttached: true)
        XCTAssertEqual(badge.brainLabel, "Claude Code CLI (sonnet) -> Anthropic (Claude)")
        XCTAssertEqual(badge.payerLabel, "Claude Subscription (Claude Code CLI)")
        XCTAssertTrue(badge.transmitsExternally)
        XCTAssertEqual(badge.motorEnvironmentLabel, "Local Mac (AX + CGEvent)")
    }

    func testRunningPIDFailureKillsBeforeStdinWrite() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let launcher = ScriptedClaudeLauncher { _ in ScriptedClaudeSubprocess() }
        let backend = ClaudeCodeHostBackend(
            configuration: makeEndpoint(),
            binaryVerifier: ValidClaudeVerifier(runningPIDPasses: false),
            launcher: launcher,
            directories: dirs
        )
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertTrue(launcher.launchedProcesses.first?.wasKilledImmediately == true)
        XCTAssertTrue(launcher.launchedProcesses.first?.writtenLines.isEmpty == true)
    }

    func testAuthStatusExitCode1AndBillingSourceRejection() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let launcher = ScriptedClaudeLauncher { cfg in
            XCTAssertEqual(cfg.arguments, ["auth", "status"])
            return ScriptedClaudeSubprocess(exitCode: 1, immediateLines: [#"{"loggedIn":false,"authMethod":"none"}"#])
        }
        let backend = ClaudeCodeHostBackend(
            configuration: makeEndpoint(),
            binaryVerifier: ValidClaudeVerifier(),
            launcher: launcher,
            directories: dirs,
            hostEnvironment: ["PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "test-dummy-scrub"]
        )
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .authRequired)
        XCTAssertNil(launcher.launchConfigurations.first?.environment["ANTHROPIC_API_KEY"])

        // M4A-B9 + R2: Enforce strict subscription authMethod allowlist and apiKeySource == nil/""/"none"
        for badAuth in [
            #"{"loggedIn":true}"#,
            #"{"loggedIn":true,"authMethod":""}"#,
            #"{"loggedIn":true,"authMethod":"bedrock"}"#,
            #"{"loggedIn":true,"authMethod":"vertex"}"#,
            #"{"loggedIn":true,"authMethod":"apiKey"}"#,
            #"{"loggedIn":true,"authMethod":"api_key"}"#,
            #"{"loggedIn":true,"authMethod":"console"}"#,
            #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"ANTHROPIC_API_KEY"}"#,
            #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"env"}"#,
            #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"config"}"#,
            #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"apiKeyHelper"}"#,
            #"{"loggedIn":true,"authMethod":123}"#,
            #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":123}"#
        ] {
            let outcome = ClaudeCodeStreamProtocol.parseAuthStatusJSON(stdout: badAuth, stderr: "", exitCode: 0)
            if case .invalid = outcome {} else {
                XCTFail("Expected .invalid for \(badAuth), got \(outcome)")
            }
        }
        for goodAuth in [
            #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#,
            #"{"loggedIn":true,"authMethod":" Claude.AI "}"#,
            #"{"loggedIn":true,"authMethod":"oauth"}"#,
            #"{"loggedIn":true,"authMethod":"subscription","apiKeySource":""}"#,
            #"{"loggedIn":true,"authMethod":"claude_ai","apiKeySource":null}"#
        ] {
            let outcome = ClaudeCodeStreamProtocol.parseAuthStatusJSON(stdout: goodAuth, stderr: "", exitCode: 0)
            if case .signedIn = outcome {} else {
                XCTFail("Expected .signedIn for \(goodAuth), got \(outcome)")
            }
        }
    }

    func testContainmentFlagsCustomRulesOffArgvInlineROIQuotaAndToolViolations() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let turnIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let modeLock = OSAllocatedUnfairLock<String>(initialState: "ok")
        let launcher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"subscriptionType":"max","authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = turnIndex.withLock { $0 += 1; return $0 }
            let behavior = modeLock.withLock { $0 }
            return ScriptedClaudeSubprocess(onWrite: { _, proc in
                proc.emit(Self.validInit)
                if n == 1 || behavior == "ok" {
                    proc.emit(Self.validResult)
                } else if behavior == "quota" {
                    proc.emit(#"{"type":"result","is_error":true,"subtype":"error","result":"5-hour usage limit reached","api_error_status":429}"#)
                } else if behavior == "rateLimitEventEpoch" {
                    proc.emit(#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1700000120}}"#)
                } else if behavior == "rateLimitEventISO" {
                    proc.emit(#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":"2023-11-14T22:14:20Z"}}"#)
                } else if behavior == "badTool" {
                    proc.emit(#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","name":"Bash"}}}"#)
                } else if behavior == "serverToolUse" {
                    proc.emit(#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"server_tool_use","name":"web_search"}}}"#)
                } else if behavior == "unnamedTool" {
                    proc.emit(#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use"}}}"#)
                } else if behavior == "assistantServerTool" {
                    proc.emit(#"{"type":"assistant","message":{"content":[{"type":"server_tool_use","name":"web_fetch"}]}}"#)
                } else if behavior == "hang" {
                    return
                }
                proc.finish()
            })
        }

        let backend = ClaudeCodeHostBackend(
            configuration: makeEndpoint(),
            binaryVerifier: ValidClaudeVerifier(),
            launcher: launcher,
            directories: dirs,
            hostEnvironment: ["PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "test-dummy-scrub"],
            now: { fixedNow }
        )
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .ready)

        // M4A-A4: Custom rules MUST stay off --system-prompt argv and go via stdin stream-json
        let secretGlobalRule = "GLOBAL_RULE_MARKER_9911"
        let secretPerAppRule = "[app:Notes] PER_APP_RULE_MARKER_8822"
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let req = DecisionRequest(
            snapshotEpoch: 1,
            payload: PromptPayload(
                systemContract: "s",
                activeCustomRules: [secretGlobalRule, secretPerAppRule],
                userUtterance: "hi",
                roiImagePNG: png
            )
        )
        var gotDecision: StepDecision?
        for try await ev in backend.decide(request: req, abortToken: .never) {
            if case .completed(let d, let tokens) = ev {
                gotDecision = d
                XCTAssertEqual(tokens, 42)
            }
        }
        XCTAssertEqual(gotDecision?.mode, .done)

        let turnIdx = try XCTUnwrap(launcher.launchConfigurations.lastIndex(where: { $0.arguments.contains("--restricted") }))
        let turnCfg = launcher.launchConfigurations[turnIdx]
        XCTAssertTrue(turnCfg.arguments.contains("--restricted"))
        XCTAssertFalse(turnCfg.arguments.contains("--bare"))
        XCTAssertNil(turnCfg.environment["ANTHROPIC_API_KEY"])
        let sysIdx = try XCTUnwrap(turnCfg.arguments.firstIndex(of: "--system-prompt"))
        let sysArg = turnCfg.arguments[sysIdx + 1]
        XCTAssertFalse(sysArg.contains(secretGlobalRule))
        XCTAssertFalse(sysArg.contains(secretPerAppRule))

        let written = try XCTUnwrap(launcher.launchedProcesses[turnIdx].writtenLines.first)
        XCTAssertTrue(written.contains("[Global Rules]"))
        XCTAssertTrue(written.contains(secretGlobalRule))
        XCTAssertTrue(written.contains("[Per-App Rules]"))
        XCTAssertTrue(written.contains(secretPerAppRule))
        XCTAssertTrue(written.contains(png.base64EncodedString()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirs.ephemeralROIDir.path))

        // M4A-B10: rate_limit_event (epoch & ISO) maps to quotaOrRateLimited with retryAfterSeconds and persists in probeReadiness()
        modeLock.withLock { $0 = "rateLimitEventEpoch" }
        do {
            for try await _ in backend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected quota error")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: 120))
        }
        if case .quotaOrRateLimited = await backend.probeReadiness() {} else { XCTFail("Expected quota persisted in probeReadiness") }
        await backend.invalidateSession()

        modeLock.withLock { $0 = "rateLimitEventISO" }
        do {
            for try await _ in backend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected quota error")
        } catch let error as ProviderError {
            if case .quotaOrRateLimited(let retry) = error {
                XCTAssertEqual(retry ?? -1, 60, accuracy: 1.0)
            } else {
                XCTFail("Expected quotaOrRateLimited, got \(error)")
            }
        }
        if case .quotaOrRateLimited = await backend.probeReadiness() {} else { XCTFail("Expected ISO quota persisted in probeReadiness") }
        await backend.invalidateSession()

        // M4A-B5: server_tool_use, unnamed tool_use, Bash all killed & rejected
        for toolMode in ["badTool", "serverToolUse", "unnamedTool", "assistantServerTool"] {
            modeLock.withLock { $0 = toolMode }
            do {
                for try await _ in backend.decide(request: req, abortToken: .never) {}
                XCTFail("Expected tool breach error for \(toolMode)")
            } catch let error as ProviderError {
                XCTAssertEqual(error, .modelUnavailable(.runtimeMissingOrInvalid))
            }
            XCTAssertTrue(launcher.launchedProcesses.last?.wasTerminated == true)
        }

        // M4A-B7: Cancel hung Claude turn cleanly
        modeLock.withLock { $0 = "hang" }
        let hangTask = Task {
            do { for try await _ in backend.decide(request: req, abortToken: .never) {} } catch {}
        }
        try await Task.sleep(for: .milliseconds(60))
        await backend.cancelActiveTurn()
        _ = await hangTask.value

        // M4A-B11: Even with readiness cache populated, swapping claudeRuntimeConfig to a symlink fails closed
        try FileManager.default.removeItem(at: dirs.claudeRuntimeConfig)
        let target = root.appendingPathComponent("evil-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: dirs.claudeRuntimeConfig, withDestinationURL: target)
        let recheck = await backend.probeReadiness()
        XCTAssertEqual(recheck, .unavailable(.runtimeMissingOrInvalid))
    }

    func testInitContainmentRejectsNonStringToolsSyntheticModelAndPreservesPreflightQuota() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let badInits: [String] = [
            #"{"type":"system","subtype":"init","tools":["StructuredOutput","Bash"],"mcp_servers":[]}"#,
            #"{"type":"system","subtype":"init","tools":["StructuredOutput",123],"mcp_servers":[]}"#,
            #"{"type":"system","subtype":"init","tools":["StructuredOutput"],"mcp_servers":[{"name":"fs"}]}"#,
            #"{"type":"system","subtype":"init","tools":["StructuredOutput"],"mcp_servers":[],"apiKeySource":"ANTHROPIC_API_KEY"}"#,
            #"{"type":"system","subtype":"init","tools":["StructuredOutput"],"mcp_servers":[],"authMethod":"console"}"#
        ]
        for initLine in badInits {
            let launcher = ScriptedClaudeLauncher { cfg in
                if cfg.arguments == ["auth", "status"] {
                    return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
                }
                return ScriptedClaudeSubprocess(onWrite: { _, proc in
                    proc.emit(initLine)
                    proc.finish()
                })
            }
            let b = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: ValidClaudeVerifier(), launcher: launcher, directories: dirs)
            let bReadiness = await b.probeReadiness()
            XCTAssertEqual(bReadiness, .unavailable(.runtimeMissingOrInvalid), "Expected rejection for \(initLine)")
        }

        // M4A-B9: <synthetic> model rejected on live turn unless auth fails cleanly into .authRequired
        let synthLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            return ScriptedClaudeSubprocess(onWrite: { _, proc in
                proc.emit(#"{"type":"system","subtype":"init","tools":["StructuredOutput"],"mcp_servers":[],"model":"<synthetic>"}"#)
                proc.emit(Self.validResult)
                proc.finish()
            })
        }
        let synthBackend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: ValidClaudeVerifier(), launcher: synthLauncher, directories: dirs)
        let synthReadiness = await synthBackend.probeReadiness()
        XCTAssertEqual(synthReadiness, .unavailable(.runtimeMissingOrInvalid))

        let synthAuthLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            return ScriptedClaudeSubprocess(onWrite: { _, proc in
                proc.emit(#"{"type":"system","subtype":"init","tools":["StructuredOutput"],"mcp_servers":[],"model":"<synthetic>"}"#)
                proc.emit(#"{"type":"result","is_error":true,"subtype":"error","result":"Not logged in","api_error_status":401}"#)
                proc.finish()
            })
        }
        let synthAuthBackend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: ValidClaudeVerifier(), launcher: synthAuthLauncher, directories: dirs)
        let synthAuthReadiness = await synthAuthBackend.probeReadiness()
        XCTAssertEqual(synthAuthReadiness, .authRequired)

        // M4A-B10: Preflight quota preserved across re-probe until reset time passes
        let nowBox = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let emitQuota = OSAllocatedUnfairLock<Bool>(initialState: true)
        let quotaLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            return ScriptedClaudeSubprocess(onWrite: { _, proc in
                proc.emit(Self.validInit)
                if emitQuota.withLock({ $0 }) {
                    proc.emit(#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1700000090}}"#)
                } else {
                    proc.emit(Self.validResult)
                }
                proc.finish()
            })
        }
        let quotaBackend = ClaudeCodeHostBackend(
            configuration: makeEndpoint(),
            binaryVerifier: ValidClaudeVerifier(),
            launcher: quotaLauncher,
            directories: dirs,
            now: { nowBox.withLock { $0 } }
        )
        let qReadiness = await quotaBackend.probeReadiness()
        XCTAssertEqual(qReadiness, .quotaOrRateLimited(retryAfterSeconds: 90))
        let qReadinessPreserved = await quotaBackend.probeReadiness()
        XCTAssertEqual(qReadinessPreserved, .quotaOrRateLimited(retryAfterSeconds: 90))
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        do {
            for try await _ in quotaBackend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected quotaOrRateLimited error")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: 90))
        }
        emitQuota.withLock { $0 = false }
        nowBox.withLock { $0 = Date(timeIntervalSince1970: 1_700_000_091) }
        let qRecovered = await quotaBackend.probeReadiness()
        XCTAssertEqual(qRecovered, .ready)
    }

    func testPreflightCacheInvalidationOnInodeMtimeAndSignOut() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let binURL = root.appendingPathComponent("claude")
        try Data("v1".utf8).write(to: binURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: binURL.path)

        let authCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let baitCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let signedIn = OSAllocatedUnfairLock<Bool>(initialState: true)
        let launcher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                authCount.withLock { $0 += 1 }
                let json = signedIn.withLock { $0 }
                    ? #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#
                    : #"{"loggedIn":false,"authMethod":"none"}"#
                return ScriptedClaudeSubprocess(exitCode: signedIn.withLock { $0 } ? 0 : 1, immediateLines: [json])
            }
            baitCount.withLock { $0 += 1 }
            return ScriptedClaudeSubprocess(onWrite: { _, proc in
                proc.emit(Self.validInit)
                proc.emit(Self.validResult)
                proc.finish()
            })
        }
        let backend = ClaudeCodeHostBackend(
            configuration: makeEndpoint(), binaryVerifier: ValidClaudeVerifier(binaryPath: binURL.path),
            launcher: launcher, directories: dirs
        )
        let r1 = await backend.probeReadiness()
        XCTAssertEqual(r1, .ready)
        XCTAssertEqual(authCount.withLock { $0 }, 1)
        XCTAssertEqual(baitCount.withLock { $0 }, 1)

        // Same inode & mtime: auth re-checked, bait turn cached
        let r2 = await backend.probeReadiness()
        XCTAssertEqual(r2, .ready)
        XCTAssertEqual(authCount.withLock { $0 }, 2)
        XCTAssertEqual(baitCount.withLock { $0 }, 1)

        // mtime change invalidates bait cache
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_120)], ofItemAtPath: binURL.path)
        let r3 = await backend.probeReadiness()
        XCTAssertEqual(r3, .ready)
        XCTAssertEqual(baitCount.withLock { $0 }, 2)

        // Atomic replace (new inode at same path) invalidates bait cache
        let replacementURL = root.appendingPathComponent("claude.new")
        try Data("v2".utf8).write(to: replacementURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_120)], ofItemAtPath: replacementURL.path)
        try FileManager.default.removeItem(at: binURL)
        try FileManager.default.moveItem(at: replacementURL, to: binURL)
        let r4 = await backend.probeReadiness()
        XCTAssertEqual(r4, .ready)
        XCTAssertEqual(baitCount.withLock { $0 }, 3)

        // External sign-out caught even when binary identity matches cache
        signedIn.withLock { $0 = false }
        let r5 = await backend.probeReadiness()
        XCTAssertEqual(r5, .authRequired)
    }

    func testCLIRuntimeAuthControllerSignOutLoginIDEOFAndContainment() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let invalidatedKinds = OSAllocatedUnfairLock<[CLIRuntimeKind]>(initialState: [])
        let codexLogoutLines = OSAllocatedUnfairLock<[String]>(initialState: [])
        let codexStillSignedInAfterLogout = OSAllocatedUnfairLock<Bool>(initialState: false)
        let codexLogoutError = OSAllocatedUnfairLock<Bool>(initialState: false)
        let claudeLogoutExitCode = OSAllocatedUnfairLock<Int32>(initialState: 0)
        let codexAccountType = OSAllocatedUnfairLock<String?>(initialState: nil)
        let emitForbiddenOnRead = OSAllocatedUnfairLock<Bool>(initialState: false)
        let loginEOF = OSAllocatedUnfairLock<Bool>(initialState: false)

        let launcher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 1, immediateLines: [#"{"loggedIn":false}"#])
            }
            if cfg.arguments.contains("login") {
                return ScriptedClaudeSubprocess(onStart: { proc in
                    proc.emit("Open https://claude.ai/oauth/device?code=ABCD-1234 to sign in")
                })
            }
            if cfg.arguments == ["auth", "logout"] {
                return ScriptedClaudeSubprocess(exitCode: claudeLogoutExitCode.withLock { $0 }, immediateLines: [])
            }
            return ScriptedClaudeSubprocess(onWrite: { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int,
                      let method = obj["method"] as? String else { return }
                switch method {
                case "initialize":
                    proc.emit("{\"id\":\(id),\"result\":{}}")
                case "account/read":
                    if emitForbiddenOnRead.withLock({ $0 }) {
                        proc.emit(#"{"method":"mcpServer/startupStatus/updated","params":{}}"#)
                        return
                    }
                    if let badType = codexAccountType.withLock({ $0 }) {
                        proc.emit("{\"id\":\(id),\"result\":{\"account\":{\"type\":\"\(badType)\"}}}")
                    } else if codexStillSignedInAfterLogout.withLock({ $0 }) {
                        proc.emit("{\"id\":\(id),\"result\":{\"account\":{\"type\":\"chatgpt\",\"email\":\"a@b.com\"}}}")
                    } else {
                        proc.emit("{\"id\":\(id),\"result\":{\"account\":null,\"requiresOpenaiAuth\":true}}")
                    }
                case "account/login/start":
                    proc.emit("{\"id\":\(id),\"result\":{\"loginId\":\"lg-1\",\"verificationUrl\":\"https://auth.openai.com/codex/device\",\"userCode\":\"WXYZ-9876\"}}")
                    if loginEOF.withLock({ $0 }) {
                        // Send mismatched loginId first (must be ignored), then premature EOF
                        proc.emit(#"{"method":"account/login/completed","params":{"loginId":"lg-WRONG","success":true}}"#)
                        proc.finish()
                    }
                case "account/login/cancel":
                    proc.emit("{\"id\":\(id),\"result\":{\"status\":\"canceled\"}}")
                case "account/logout":
                    codexLogoutLines.withLock { $0.append(line) }
                    if codexLogoutError.withLock({ $0 }) {
                        proc.emit("{\"id\":\(id),\"error\":{\"message\":\"logout rejected\"}}")
                    } else {
                        proc.emit("{\"id\":\(id),\"result\":{}}")
                    }
                default: break
                }
            })
        }

        let auth = CLIRuntimeAuthController(
            binaryVerifier: ValidClaudeVerifier(),
            launcher: launcher,
            directories: dirs,
            onAuthSessionInvalidated: { kind in invalidatedKinds.withLock { $0.append(kind) } }
        )

        // Claude flow + sign-out invalidation callback
        let claudeInitPhase = await auth.refreshStatus(for: .claudeCodeCLI).phase
        XCTAssertEqual(claudeInitPhase, .signedOut)
        _ = await auth.startSignIn(for: .claudeCodeCLI)
        try await Task.sleep(for: .milliseconds(50))
        let claudeSnapPhase = await auth.snapshot(for: .claudeCodeCLI).phase
        XCTAssertTrue(claudeSnapPhase.isSigningIn)
        let claudeCancelPhase = await auth.cancelSignIn(for: .claudeCodeCLI).phase
        XCTAssertEqual(claudeCancelPhase, .signedOut)
        let claudeSignOutPhase = await auth.signOut(for: .claudeCodeCLI).phase
        XCTAssertEqual(claudeSignOutPhase, .signedOut)
        XCTAssertEqual(invalidatedKinds.withLock { $0 }, [.claudeCodeCLI])

        // M4A-B6: Claude logout non-zero exit fails to .error
        claudeLogoutExitCode.withLock { $0 = 1 }
        let claudeLogoutFailPhase = await auth.signOut(for: .claudeCodeCLI).phase
        if case .error = claudeLogoutFailPhase {} else {
            XCTFail("Expected .error when claude auth logout exits non-zero")
        }

        // Codex flow + cancel status + logout omits params + invalidation callback
        let codexInitPhase = await auth.refreshStatus(for: .codexCLI).phase
        XCTAssertEqual(codexInitPhase, .signedOut)
        let codexLogin = await auth.startSignIn(for: .codexCLI)
        if case .signingIn(let url, let code, _) = codexLogin.phase {
            XCTAssertEqual(url, "https://auth.openai.com/codex/device")
            XCTAssertEqual(code, "WXYZ-9876")
        } else {
            XCTFail("Expected codex .signingIn phase, got \(codexLogin.phase)")
        }
        let codexCancelPhase = await auth.cancelSignIn(for: .codexCLI).phase
        XCTAssertEqual(codexCancelPhase, .signedOut)
        let codexSignOutPhase = await auth.signOut(for: .codexCLI).phase
        XCTAssertEqual(codexSignOutPhase, .signedOut)
        let logoutRaw = try XCTUnwrap(codexLogoutLines.withLock { $0.first })
        XCTAssertFalse(logoutRaw.contains("\"params\""), "Codex account/logout must omit params completely")
        XCTAssertEqual(invalidatedKinds.withLock { $0 }, [.claudeCodeCLI, .codexCLI])

        // M4A-B6: Logout RPC error or still-signed-in recheck fails to .error
        codexLogoutError.withLock { $0 = true }
        if case .error = await auth.signOut(for: .codexCLI).phase {} else {
            XCTFail("Expected .error on logout RPC error")
        }
        codexLogoutError.withLock { $0 = false }
        codexStillSignedInAfterLogout.withLock { $0 = true }
        if case .error = await auth.signOut(for: .codexCLI).phase {} else {
            XCTFail("Expected .error when still signed in after logout")
        }
        codexStillSignedInAfterLogout.withLock { $0 = false }

        // M4A-B9: apiKey account rejected in auth controller
        codexAccountType.withLock { $0 = "apiKey" }
        if case .error = await auth.refreshStatus(for: .codexCLI).phase {} else {
            XCTFail("Expected .error for apiKey account type")
        }
        codexAccountType.withLock { $0 = nil }

        // M4A-B4: Forbidden notification in auth controller kills process & records .runtimeInvalid
        emitForbiddenOnRead.withLock { $0 = true }
        if case .runtimeInvalid = await auth.refreshStatus(for: .codexCLI).phase {} else {
            XCTFail("Expected .runtimeInvalid on forbidden notification in auth controller")
        }
        XCTAssertTrue(launcher.launchedProcesses.last?.wasKilledImmediately == true)
        emitForbiddenOnRead.withLock { $0 = false }

        // M4A-A1: Mismatched loginId ignored + premature EOF transitions to .error
        loginEOF.withLock { $0 = true }
        _ = await auth.startSignIn(for: .codexCLI)
        try await Task.sleep(for: .milliseconds(80))
        if case .error = await auth.snapshot(for: .codexCLI).phase {} else {
            XCTFail("Expected .error on premature EOF before matching loginId completion")
        }
        loginEOF.withLock { $0 = false }

        // M4A-A1: Missing or empty loginId rejected on account/login/start
        for badLoginIDJSON in [#"{"verificationUrl":"https://auth.openai.com/codex/device"}"#, #"{"loginId":"   "}"#] {
            let badLoginLauncher = ScriptedClaudeLauncher { cfg in
                ScriptedClaudeSubprocess(onWrite: { line, proc in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                    if method == "initialize" { proc.emit("{\"id\":\(id),\"result\":{}}") }
                    if method == "account/login/start" { proc.emit("{\"id\":\(id),\"result\":\(badLoginIDJSON)}") }
                })
            }
            let badAuth = CLIRuntimeAuthController(binaryVerifier: ValidClaudeVerifier(), launcher: badLoginLauncher, directories: dirs)
            if case .error = await badAuth.startSignIn(for: .codexCLI).phase {} else {
                XCTFail("Expected .error for bad loginId payload \(badLoginIDJSON)")
            }
            XCTAssertEqual(badLoginLauncher.launchedProcesses.first?.wasTerminated, true)
        }

        // M4A-A1: cancelSignIn sends account/login/cancel BEFORE cancelling monitor (even when cancel tears down nextLine)
        let cancelReceivedBeforeTerminate = OSAllocatedUnfairLock<Bool>(initialState: false)
        final class CancelOrderSubprocess: CLILineSubprocess, @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<Bool>(initialState: true)
            private let continuation: AsyncStream<String>.Continuation
            let stdoutLines: AsyncStream<String>
            private let cancelReceivedBeforeTerminate: OSAllocatedUnfairLock<Bool>
            private let ignoreCancel: Bool
            init(cancelReceivedBeforeTerminate: OSAllocatedUnfairLock<Bool>, ignoreCancel: Bool = false) {
                self.cancelReceivedBeforeTerminate = cancelReceivedBeforeTerminate
                self.ignoreCancel = ignoreCancel
                var cap: AsyncStream<String>.Continuation!
                self.stdoutLines = AsyncStream<String> { cap = $0 }
                self.continuation = cap
            }
            var isRunning: Bool { lock.withLock { $0 } }
            var processIdentifier: pid_t? { 8888 }
            func writeLine(_ line: String) async throws {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                switch method {
                case "initialize": continuation.yield("{\"id\":\(id),\"result\":{}}")
                case "account/read": continuation.yield("{\"id\":\(id),\"result\":{\"account\":null}}")
                case "account/login/start": continuation.yield("{\"id\":\(id),\"result\":{\"loginId\":\"lg-cancel-1\"}}")
                case "account/login/cancel":
                    if lock.withLock({ $0 }) { cancelReceivedBeforeTerminate.withLock { $0 = true } }
                    if !ignoreCancel { continuation.yield("{\"id\":\(id),\"result\":{\"status\":\"canceled\"}}") }
                default: break
                }
            }
            func closeStdin() async {}
            func stderrSnapshot() -> String { "" }
            func waitForExit() async -> Int32 { 0 }
            func terminate(graceSeconds: TimeInterval) async { lock.withLock { $0 = false }; continuation.finish() }
            func killImmediately() async { await terminate(graceSeconds: 0) }
        }
        struct SingleFactoryLauncher: CLISubprocessLaunching {
            let make: @Sendable () -> any CLILineSubprocess
            func launch(_ configuration: CLISubprocessLaunchConfiguration) throws -> any CLILineSubprocess { make() }
        }
        let orderAuth = CLIRuntimeAuthController(
            binaryVerifier: ValidClaudeVerifier(),
            launcher: SingleFactoryLauncher { CancelOrderSubprocess(cancelReceivedBeforeTerminate: cancelReceivedBeforeTerminate) },
            directories: dirs
        )
        _ = await orderAuth.startSignIn(for: .codexCLI)
        let cancelSnap = await orderAuth.cancelSignIn(for: .codexCLI)
        XCTAssertEqual(cancelSnap.phase, .signedOut)
        XCTAssertTrue(cancelReceivedBeforeTerminate.withLock { $0 })

        let ignoredCancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let timeoutAuth = CLIRuntimeAuthController(
            binaryVerifier: ValidClaudeVerifier(),
            launcher: SingleFactoryLauncher { CancelOrderSubprocess(cancelReceivedBeforeTerminate: ignoredCancelFlag, ignoreCancel: true) },
            directories: dirs,
            codexCancelTimeoutSeconds: 0.15
        )
        _ = await timeoutAuth.startSignIn(for: .codexCLI)
        let timeoutSnap = await timeoutAuth.cancelSignIn(for: .codexCLI)
        if case .error(let msg) = timeoutSnap.phase {
            XCTAssertTrue(msg.lowercased().contains("timed out"))
        } else {
            XCTFail("Expected timeout .error on ignored account/login/cancel, got \(timeoutSnap.phase)")
        }

        // M4A-B4 & B6: id: null serverRequest and malformed account/read in auth controller
        let nullIDAuthLauncher = ScriptedClaudeLauncher { _ in
            ScriptedClaudeSubprocess(onWrite: { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "initialize" { proc.emit("{\"id\":\(id),\"result\":{}}") }
                if method == "account/read" { proc.emit(#"{"id":null,"method":"custom/evil","params":{}}"#) }
            })
        }
        let nullIDAuth = CLIRuntimeAuthController(binaryVerifier: ValidClaudeVerifier(), launcher: nullIDAuthLauncher, directories: dirs)
        if case .runtimeInvalid = await nullIDAuth.refreshStatus(for: .codexCLI).phase {} else {
            XCTFail("Expected .runtimeInvalid for id: null serverRequest in auth controller")
        }

        let missingAcctLauncher = ScriptedClaudeLauncher { _ in
            ScriptedClaudeSubprocess(onWrite: { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "initialize" { proc.emit("{\"id\":\(id),\"result\":{}}") }
                if method == "account/read" { proc.emit("{\"id\":\(id),\"result\":{}}") }
            })
        }
        let missingAcctAuth = CLIRuntimeAuthController(binaryVerifier: ValidClaudeVerifier(), launcher: missingAcctLauncher, directories: dirs)
        if case .error = await missingAcctAuth.refreshStatus(for: .codexCLI).phase {} else {
            XCTFail("Expected .error (not .signedOut) when account key is missing")
        }

        // M4A-B6: Process-wide CLIRuntimeSessionRegistry invalidates ClaudeCodeHostBackend with nil callback
        let registry = CLIRuntimeSessionRegistry()
        let claudeBin = root.appendingPathComponent("claude-reg")
        try Data("v1".utf8).write(to: claudeBin)
        let regAuthCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let regBaitCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let regLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                let n = regAuthCount.withLock { $0 += 1; return $0 }
                let json = n == 1
                    ? #"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#
                    : #"{"loggedIn":false,"authMethod":"none"}"#
                return ScriptedClaudeSubprocess(exitCode: n == 1 ? 0 : 1, immediateLines: [json])
            }
            if cfg.arguments == ["auth", "logout"] { return ScriptedClaudeSubprocess(exitCode: 0) }
            regBaitCount.withLock { $0 += 1 }
            return ScriptedClaudeSubprocess(onWrite: { _, proc in
                proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
            })
        }
        let regBackend = ClaudeCodeHostBackend(
            configuration: makeEndpoint(), binaryVerifier: ValidClaudeVerifier(binaryPath: claudeBin.path),
            launcher: regLauncher, directories: dirs, sessionRegistry: registry
        )
        let regAuth = CLIRuntimeAuthController(
            binaryVerifier: ValidClaudeVerifier(binaryPath: claudeBin.path), launcher: regLauncher,
            directories: dirs, onAuthSessionInvalidated: nil, sessionRegistry: registry
        )
        let regReady = await regBackend.probeReadiness()
        XCTAssertEqual(regReady, .ready)
        XCTAssertEqual(regBaitCount.withLock { $0 }, 1)
        let regOut = await regAuth.signOut(for: .claudeCodeCLI)
        XCTAssertEqual(regOut.phase, .signedOut)
        // Because registry invalidated verifiedPassedBinaryIdentity, even if auth becomes signedIn again bait turn reruns
        regAuthCount.withLock { $0 = 0 }
        let regReady2 = await regBackend.probeReadiness()
        XCTAssertEqual(regReady2, .ready)
        XCTAssertEqual(regBaitCount.withLock { $0 }, 2)

        // M4A-B11: Post-logout directory tamper blocked inside low-level spawn helper
        let tamperStatusCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let tamperLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "logout"] {
                try? FileManager.default.removeItem(at: dirs.claudeRuntimeConfig)
                let evil = root.appendingPathComponent("evil-post-logout", isDirectory: true)
                try? FileManager.default.createDirectory(at: evil, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? FileManager.default.createSymbolicLink(at: dirs.claudeRuntimeConfig, withDestinationURL: evil)
                return ScriptedClaudeSubprocess(exitCode: 0)
            }
            if cfg.arguments == ["auth", "status"] { tamperStatusCount.withLock { $0 += 1 } }
            return ScriptedClaudeSubprocess(exitCode: 1, immediateLines: [#"{"loggedIn":false}"#])
        }
        let tamperAuth = CLIRuntimeAuthController(binaryVerifier: ValidClaudeVerifier(), launcher: tamperLauncher, directories: dirs)
        if case .runtimeInvalid = await tamperAuth.signOut(for: .claudeCodeCLI).phase {} else {
            XCTFail("Expected .runtimeInvalid when claudeRuntimeConfig becomes symlink before post-logout re-check")
        }
        XCTAssertEqual(tamperStatusCount.withLock { $0 }, 0)
    }

    private static func decodedUserText(fromStreamLine line: String) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let message = obj["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return "" }
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    func testRound3_B7_ConsumerCancelAndB10_IndefiniteQuotaPersistence() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeBin = root.appendingPathComponent("claude-official")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin)
        let verifier = ValidClaudeVerifier(binaryPath: fakeBin.path)

        // B7: Stream consumer cancellation with abortToken: .never terminates REAL Claude CLI user turn (not re-preflight).
        let reqB7 = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "real-user-turn-b7"))
        let enteredTurn = expectation(description: "claude entered hung real user turn")
        let callCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let launcher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = callCount.withLock { v -> Int in v += 1; return v }
            return ScriptedClaudeSubprocess(onWrite: { line, proc in
                proc.emit(Self.validInit)
                if n == 1 {
                    XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                    proc.emit(Self.validResult); proc.finish()
                } else {
                    let userText = Self.decodedUserText(fromStreamLine: line)
                    XCTAssertTrue(userText.contains("real-user-turn-b7"))
                    XCTAssertFalse(userText.contains(CLIToolBaitPreflight.prompt))
                    enteredTurn.fulfill()
                }
            })
        }
        let backend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier, launcher: launcher, directories: dirs)
        let ready = await backend.probeReadiness(); XCTAssertEqual(ready, .ready)
        let streamTask = Task { for try await _ in backend.decide(request: reqB7, abortToken: .never) {} }
        await fulfillment(of: [enteredTurn], timeout: 3.0)
        streamTask.cancel()
        _ = try? await streamTask.value
        XCTAssertEqual(callCount.withLock { $0 }, 2)
        XCTAssertTrue(launcher.launchedProcesses.last?.wasTerminated == true)

        // B10: Indefinite live-turn quota persists across repeated decide() and probeReadiness() until invalidateSession().
        let reqB10 = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "real-user-turn-b10"))
        let qCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let qLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = qCalls.withLock { v -> Int in v += 1; return v }
            return ScriptedClaudeSubprocess(onWrite: { line, proc in
                proc.emit(Self.validInit)
                if n == 1 {
                    XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                    proc.emit(Self.validResult); proc.finish()
                } else {
                    let userText = Self.decodedUserText(fromStreamLine: line)
                    XCTAssertTrue(userText.contains("real-user-turn-b10"))
                    XCTAssertFalse(userText.contains(CLIToolBaitPreflight.prompt))
                    proc.emit(#"{"type":"result","is_error":true,"subtype":"error","result":"5-hour usage limit reached","api_error_status":429}"#); proc.finish()
                }
            })
        }
        let qBackend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier, launcher: qLauncher, directories: dirs)
        let qInit = await qBackend.probeReadiness(); XCTAssertEqual(qInit, .ready)
        for _ in 0..<2 {
            do { for try await _ in qBackend.decide(request: reqB10, abortToken: .never) {}; XCTFail("Expected quota") }
            catch let err as ProviderError { XCTAssertEqual(err, .quotaOrRateLimited(retryAfterSeconds: nil)) }
            let recheck = await qBackend.probeReadiness()
            XCTAssertEqual(recheck, .quotaOrRateLimited(retryAfterSeconds: nil))
        }
        XCTAssertEqual(qCalls.withLock { $0 }, 2)
        await qBackend.invalidateSession()
    }

    func testRound4_B6_PIDInvalidationAndB10_QuotaSurvivesTempVerifyFailure() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeBin = root.appendingPathComponent("claude-official")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin)
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "real-user-turn-b10-recovery"))

        struct ToggleClaudeVerifier: CLIBinaryVerifying {
            let staticValid: OSAllocatedUnfairLock<Bool>
            let pidValid: OSAllocatedUnfairLock<Bool>
            let binaryPath: String
            func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification {
                if staticValid.withLock({ $0 }) { return ValidClaudeVerifier(binaryPath: binaryPath).verify(kind: kind, explicitPath: explicitPath) }
                return CLIRuntimeBinaryVerification(resolvedPath: nil, teamIdentifier: nil, signingIdentifier: nil, isValidOfficialSignature: false, diagnosticMessage: "temp fail")
            }
            func verifyRunningProcess(pid: pid_t, kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification {
                if pidValid.withLock({ $0 }) { return ValidClaudeVerifier(binaryPath: binaryPath).verifyRunningProcess(pid: pid, kind: kind) }
                return CLIRuntimeBinaryVerification(resolvedPath: nil, teamIdentifier: nil, signingIdentifier: nil, isValidOfficialSignature: false, diagnosticMessage: "pid fail")
            }
        }

        // B6: Running PID signature failure mid-refresh invalidates previously signed-in Claude session.
        let sValid = OSAllocatedUnfairLock<Bool>(initialState: true)
        let pValid = OSAllocatedUnfairLock<Bool>(initialState: true)
        let invalidated = OSAllocatedUnfairLock<Int>(initialState: 0)
        let b6Launcher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            return ScriptedClaudeSubprocess(exitCode: 0)
        }
        let auth = CLIRuntimeAuthController(
            binaryVerifier: ToggleClaudeVerifier(staticValid: sValid, pidValid: pValid, binaryPath: fakeBin.path),
            launcher: b6Launcher, directories: dirs,
            onAuthSessionInvalidated: { _ in invalidated.withLock { $0 += 1 } }
        )
        let signedInSnap = await auth.refreshStatus(for: .claudeCodeCLI)
        guard case .signedIn = signedInSnap.phase else { return XCTFail("Expected .signedIn") }
        pValid.withLock { $0 = false }
        let badSnap = await auth.refreshStatus(for: .claudeCodeCLI)
        guard case .runtimeInvalid = badSnap.phase else { return XCTFail("Expected .runtimeInvalid, got \(badSnap.phase)") }
        XCTAssertEqual(invalidated.withLock { $0 }, 1)

        // B10: Temporary signature verification failure + recovery preserves indefinite quota until invalidateSession().
        pValid.withLock { $0 = true }
        let qCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let qLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = qCalls.withLock { v -> Int in v += 1; return v }
            return ScriptedClaudeSubprocess(onWrite: { line, proc in
                proc.emit(Self.validInit)
                if n == 1 {
                    XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                    proc.emit(Self.validResult); proc.finish()
                } else {
                    let userText = Self.decodedUserText(fromStreamLine: line)
                    XCTAssertTrue(userText.contains("real-user-turn-b10-recovery"))
                    XCTAssertFalse(userText.contains(CLIToolBaitPreflight.prompt))
                    proc.emit(#"{"type":"result","is_error":true,"subtype":"error","result":"5-hour usage limit reached","api_error_status":429}"#); proc.finish()
                }
            })
        }
        let qBackend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: ToggleClaudeVerifier(staticValid: sValid, pidValid: pValid, binaryPath: fakeBin.path), launcher: qLauncher, directories: dirs)
        let qReady = await qBackend.probeReadiness(); XCTAssertEqual(qReady, .ready)
        do { for try await _ in qBackend.decide(request: req, abortToken: .never) {}; XCTFail("Expected quota") }
        catch let err as ProviderError { XCTAssertEqual(err, .quotaOrRateLimited(retryAfterSeconds: nil)) }
        let callsBeforeTempFail = qCalls.withLock { $0 }
        let launchesBeforeRecovery = qLauncher.launchedProcesses.count
        XCTAssertEqual(callsBeforeTempFail, 2)
        sValid.withLock { $0 = false }
        let tempUnavail = await qBackend.probeReadiness()
        XCTAssertEqual(tempUnavail, .unavailable(.runtimeMissingOrInvalid))
        sValid.withLock { $0 = true }
        let recovered = await qBackend.probeReadiness()
        XCTAssertEqual(recovered, .quotaOrRateLimited(retryAfterSeconds: nil))
        XCTAssertEqual(qCalls.withLock { $0 }, callsBeforeTempFail)
        XCTAssertEqual(qLauncher.launchedProcesses.count, launchesBeforeRecovery)
        await qBackend.invalidateSession()
    }

    func testRound6_B6_InvalidateDuringAuthStatusAndBaitDoesNotCachePreflight() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeBin = root.appendingPathComponent("claude-official")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin)
        let verifier = ValidClaudeVerifier(binaryPath: fakeBin.path)

        // Subcase 1: invalidateSession() during `auth status` aborts with .authRequired and skips bait + caching.
        let authStarted = expectation(description: "auth status started")
        let hangAuth = OSAllocatedUnfairLock<Bool>(initialState: true)
        let baitCalls1 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let authProcBox = OSAllocatedUnfairLock<ScriptedClaudeSubprocess?>(initialState: nil)
        let launcher1 = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                if hangAuth.withLock({ $0 }) {
                    return ScriptedClaudeSubprocess(onStart: { proc in
                        authProcBox.withLock { $0 = proc }
                        proc.emit(#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#)
                        authStarted.fulfill()
                    })
                }
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            baitCalls1.withLock { $0 += 1 }
            return ScriptedClaudeSubprocess(onWrite: { line, proc in
                XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
            })
        }
        let backend1 = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier, launcher: launcher1, directories: dirs)
        let probe1 = Task { await backend1.probeReadiness() }
        await fulfillment(of: [authStarted], timeout: 3.0)
        await backend1.invalidateSession()
        let res1 = await probe1.value
        XCTAssertEqual(res1, .authRequired)
        XCTAssertTrue(authProcBox.withLock { $0?.wasTerminated } == true)
        XCTAssertEqual(baitCalls1.withLock { $0 }, 0)

        hangAuth.withLock { $0 = false }
        let res1After = await backend1.probeReadiness()
        XCTAssertEqual(res1After, .ready)
        XCTAssertEqual(baitCalls1.withLock { $0 }, 1)

        // Subcase 2: invalidateSession() during bait turn terminates bait and does NOT populate preflight cache.
        let baitStarted = expectation(description: "bait turn started")
        let baitCalls2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let baitProcBox = OSAllocatedUnfairLock<ScriptedClaudeSubprocess?>(initialState: nil)
        let launcher2 = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = baitCalls2.withLock { v -> Int in v += 1; return v }
            return ScriptedClaudeSubprocess(onWrite: { line, proc in
                XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                proc.emit(Self.validInit); proc.emit(Self.validResult)
                if n == 1 {
                    baitProcBox.withLock { $0 = proc }
                    baitStarted.fulfill()
                } else {
                    proc.finish()
                }
            })
        }
        let backend2 = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier, launcher: launcher2, directories: dirs)
        let probe2 = Task { await backend2.probeReadiness() }
        await fulfillment(of: [baitStarted], timeout: 3.0)
        await backend2.invalidateSession()
        let res2 = await probe2.value
        XCTAssertEqual(res2, .authRequired)
        XCTAssertTrue(baitProcBox.withLock { $0?.wasTerminated } == true)

        let res2After = await backend2.probeReadiness()
        XCTAssertEqual(res2After, .ready)
        XCTAssertEqual(baitCalls2.withLock { $0 }, 2)
    }

    func testRound7_B6_StaleGenBaitFailureDoesNotWipeNewerPreflightCache() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeBin = root.appendingPathComponent("claude-official")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin)
        let verifier = ValidClaudeVerifier(binaryPath: fakeBin.path)

        let baitAEnteredExit = expectation(description: "baitA suspended in waitForExit")
        let baitCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let exitResumeBox = OSAllocatedUnfairLock<CheckedContinuation<Int32, Never>?>(initialState: nil)
        let launcher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = baitCalls.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                return ScriptedClaudeSubprocess(
                    onWrite: { line, proc in
                        XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                        proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
                    },
                    onWaitForExit: {
                        await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                            exitResumeBox.withLock { $0 = cont }
                            baitAEnteredExit.fulfill()
                        }
                    }
                )
            }
            return ScriptedClaudeSubprocess(onWrite: { line, proc in
                XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
            })
        }
        let backend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier, launcher: launcher, directories: dirs)
        let probeA = Task { await backend.probeReadiness() }
        await fulfillment(of: [baitAEnteredExit], timeout: 3.0)
        await backend.invalidateSession()

        let readyB = await backend.probeReadiness()
        XCTAssertEqual(readyB, .ready)
        XCTAssertEqual(baitCalls.withLock { $0 }, 2)

        exitResumeBox.withLock { let c = $0; $0 = nil; return c }?.resume(returning: Int32(1))
        let resA = await probeA.value
        XCTAssertEqual(resA, .authRequired)

        let readyC = await backend.probeReadiness()
        XCTAssertEqual(readyC, .ready)
        XCTAssertEqual(baitCalls.withLock { $0 }, 2)
    }

    func testRound8_B6_InvalidateWhileWaitingForPriorTurnRejectsWithAuthRequired() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeBin = root.appendingPathComponent("claude-official")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin)
        let verifier = ValidClaudeVerifier(binaryPath: fakeBin.path)
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "real-turn"))

        let turn1WaitingExit = expectation(description: "turn1 suspended in waitForExit")
        let turn2CancelledTurn1 = expectation(description: "turn2 cancelled turn1 and is awaiting prior.value")
        let turnCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let exitResumeBox = OSAllocatedUnfairLock<CheckedContinuation<Int32, Never>?>(initialState: nil)
        let launcher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = turnCalls.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                return ScriptedClaudeSubprocess(onWrite: { line, proc in
                    XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                    proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
                })
            }
            return ScriptedClaudeSubprocess(
                onWrite: { _, proc in
                    proc.emit(Self.validInit); proc.finish()
                },
                onWaitForExit: {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                            exitResumeBox.withLock { $0 = cont }
                            if n == 2 { turn1WaitingExit.fulfill() }
                        }
                    } onCancel: {
                        if n == 2 { turn2CancelledTurn1.fulfill() }
                    }
                }
            )
        }
        let backend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier, launcher: launcher, directories: dirs)
        let ready = await backend.probeReadiness(); XCTAssertEqual(ready, .ready)

        let turn1 = Task { for try await _ in backend.decide(request: req, abortToken: .never) {} }
        await fulfillment(of: [turn1WaitingExit], timeout: 3.0)
        let turn2 = Task { () -> Error? in
            do { for try await _ in backend.decide(request: req, abortToken: .never) {}; return nil }
            catch { return error }
        }
        await fulfillment(of: [turn2CancelledTurn1], timeout: 3.0)
        await backend.invalidateSession()
        exitResumeBox.withLock { let c = $0; $0 = nil; return c }?.resume(returning: Int32(0))
        _ = try? await turn1.value
        let turn2Err = await turn2.value
        XCTAssertEqual(turn2Err as? ProviderError, .authRequired)
        XCTAssertEqual(turnCalls.withLock { $0 }, 2)
    }

    private func waitForTurnWaiters(_ backend: ClaudeCodeHostBackend, count: Int) async {
        for _ in 0..<2_000 {
            if await backend.turnWaiterCountForTesting >= count { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for \(count) turn waiter(s)")
    }

    func testRound9_B10_TimedQuotaDoesNotExtendAndThreeConcurrentTurnsSerialize() async throws {
        // Subcase 1 (B10): Cached timed quota expiry is NOT extended when an in-flight turn observes it later.
        let (root1, dirs1) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root1) }
        let fakeBin1 = root1.appendingPathComponent("claude-official")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin1)
        let verifier1 = ValidClaudeVerifier(binaryPath: fakeBin1.path)
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "real-turn"))

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let nowBox = OSAllocatedUnfairLock<Date>(initialState: t0)
        let turn1WaitingExit = expectation(description: "claude b10 turn1 waiting exit")
        let qCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let qExitBox = OSAllocatedUnfairLock<CheckedContinuation<Int32, Never>?>(initialState: nil)
        let qLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = qCalls.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                return ScriptedClaudeSubprocess(onWrite: { line, proc in
                    XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                    proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
                })
            } else if n == 2 {
                return ScriptedClaudeSubprocess(
                    onWrite: { _, proc in
                        proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
                    },
                    onWaitForExit: {
                        await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                            qExitBox.withLock { $0 = cont }
                            turn1WaitingExit.fulfill()
                        }
                    }
                )
            } else if n == 3 {
                return ScriptedClaudeSubprocess(
                    onWrite: { line, proc in
                        XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                        proc.emit(Self.validInit)
                        proc.emit(#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1700000090}}"#)
                        proc.finish()
                    },
                    onTerminate: {
                        nowBox.withLock { $0 = t0.addingTimeInterval(15) }
                    }
                )
            } else {
                return ScriptedClaudeSubprocess(onWrite: { line, proc in
                    XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                    proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
                })
            }
        }
        let qBackend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier1, launcher: qLauncher, directories: dirs1, now: { nowBox.withLock { $0 } })
        let turn1 = Task { () -> Error? in
            do { for try await _ in qBackend.decide(request: req, abortToken: .never) {}; return nil }
            catch { return error }
        }
        await fulfillment(of: [turn1WaitingExit], timeout: 3.0)

        let origAttrs = try FileManager.default.attributesOfItem(atPath: fakeBin1.path)
        let origMtime = (origAttrs[.modificationDate] as? Date) ?? t0
        try FileManager.default.setAttributes([.modificationDate: origMtime.addingTimeInterval(2)], ofItemAtPath: fakeBin1.path)

        let probe75 = await qBackend.probeReadiness()
        XCTAssertEqual(probe75, .quotaOrRateLimited(retryAfterSeconds: 75))

        nowBox.withLock { $0 = t0.addingTimeInterval(60) }
        qExitBox.withLock { let c = $0; $0 = nil; return c }?.resume(returning: Int32(0))
        let turn1Err = await turn1.value
        guard case .quotaOrRateLimited(let retryOpt) = turn1Err as? ProviderError, let retry = retryOpt else {
            return XCTFail("Expected .quotaOrRateLimited with remaining retryAfterSeconds, got \(String(describing: turn1Err))")
        }
        XCTAssertLessThan(abs(retry - 30.0), 0.01)

        let probe30 = await qBackend.probeReadiness()
        XCTAssertEqual(probe30, .quotaOrRateLimited(retryAfterSeconds: 30))

        nowBox.withLock { $0 = t0.addingTimeInterval(90) }
        let probeReady = await qBackend.probeReadiness()
        XCTAssertEqual(probeReady, .ready)
        XCTAssertEqual(qCalls.withLock { $0 }, 4)
        await qBackend.invalidateSession()

        // Subcase 2 (B6/B7): Three concurrent decide() turns serialize strictly (maxConcurrent == 1).
        let (root2, dirs2) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root2) }
        let fakeBin2 = root2.appendingPathComponent("claude-official")
        try Data("#!/bin/sh\n".utf8).write(to: fakeBin2)
        let verifier2 = ValidClaudeVerifier(binaryPath: fakeBin2.path)

        let c1Waiting = expectation(description: "claude t1 waiting exit")
        struct TurnState {
            var count = 0
            var inFlight = 0
            var maxConcurrent = 0
            var loserExited = false
            var t1Cancelled = false
            var t1Resumed = false
            var t1Cont: CheckedContinuation<Int32, Never>?
            var t2HoldCancelled = false
            var t2HoldResumed = false
            var t2HoldCont: CheckedContinuation<Int32, Never>?
        }
        let state = OSAllocatedUnfairLock<TurnState>(initialState: TurnState())
        let cLauncher = ScriptedClaudeLauncher { cfg in
            if cfg.arguments == ["auth", "status"] {
                return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
            }
            let n = state.withLock { s -> Int in s.count += 1; return s.count }
            if n == 1 {
                return ScriptedClaudeSubprocess(onWrite: { line, proc in
                    XCTAssertTrue(Self.decodedUserText(fromStreamLine: line).contains(CLIToolBaitPreflight.prompt))
                    proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
                })
            }
            let turnActiveLock = OSAllocatedUnfairLock<Bool>(initialState: false)
            let endProcTurnOnce: @Sendable () -> Void = {
                let shouldDec = turnActiveLock.withLock { a -> Bool in
                    guard a else { return false }
                    a = false; return true
                }
                if shouldDec { state.withLock { if $0.inFlight > 0 { $0.inFlight -= 1 } } }
            }
            return ScriptedClaudeSubprocess(
                onWrite: { _, proc in
                    if turnActiveLock.withLock({ a -> Bool in if a { return false }; a = true; return true }) {
                        state.withLock { s in
                            s.inFlight += 1
                            s.maxConcurrent = max(s.maxConcurrent, s.inFlight)
                        }
                    }
                    proc.emit(Self.validInit); proc.emit(Self.validResult); proc.finish()
                },
                onWaitForExit: {
                    if n == 2 {
                        let code = await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                            state.withLock { s in s.t1Cont = cont }
                            c1Waiting.fulfill()
                        }
                        endProcTurnOnce()
                        return code
                    } else if n == 3 {
                        let code = await withTaskCancellationHandler {
                            await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                                let resumeNow = state.withLock { s -> Bool in
                                    if s.loserExited || s.t2HoldCancelled || s.t2HoldResumed { s.t2HoldResumed = true; return true }
                                    s.t2HoldCont = cont
                                    return false
                                }
                                if resumeNow { cont.resume(returning: Int32(0)) }
                            }
                        } onCancel: {
                            let cont = state.withLock { s -> CheckedContinuation<Int32, Never>? in
                                s.t2HoldCancelled = true
                                guard !s.t2HoldResumed, let c = s.t2HoldCont else { return nil }
                                s.t2HoldResumed = true; s.t2HoldCont = nil; return c
                            }
                            cont?.resume(returning: Int32(0))
                        }
                        endProcTurnOnce()
                        return code
                    } else {
                        endProcTurnOnce()
                        return Int32(0)
                    }
                },
                onTerminate: {
                    endProcTurnOnce()
                }
            )
        }
        let cBackend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: verifier2, launcher: cLauncher, directories: dirs2)
        let ready2 = await cBackend.probeReadiness(); XCTAssertEqual(ready2, .ready)

        let t1 = Task { () -> Error? in
            do { for try await _ in cBackend.decide(request: req, abortToken: .never) {}; return nil }
            catch { return error }
        }
        await fulfillment(of: [c1Waiting], timeout: 3.0)
        let t2 = Task { () -> Error? in
            let err: Error?
            do { for try await _ in cBackend.decide(request: req, abortToken: .never) {}; err = nil }
            catch { err = error }
            let cont = state.withLock { s -> CheckedContinuation<Int32, Never>? in
                s.loserExited = true
                guard !s.t2HoldResumed, let c = s.t2HoldCont else { return nil }
                s.t2HoldResumed = true; s.t2HoldCont = nil; return c
            }
            cont?.resume(returning: Int32(0))
            return err
        }
        let t3 = Task { () -> Error? in
            let err: Error?
            do { for try await _ in cBackend.decide(request: req, abortToken: .never) {}; err = nil }
            catch { err = error }
            let cont = state.withLock { s -> CheckedContinuation<Int32, Never>? in
                s.loserExited = true
                guard !s.t2HoldResumed, let c = s.t2HoldCont else { return nil }
                s.t2HoldResumed = true; s.t2HoldCont = nil; return c
            }
            cont?.resume(returning: Int32(0))
            return err
        }
        await waitForTurnWaiters(cBackend, count: 2)
        let t1Cont = state.withLock { s -> CheckedContinuation<Int32, Never>? in
            guard !s.t1Resumed, let c = s.t1Cont else { return nil }
            s.t1Resumed = true; s.t1Cont = nil; return c
        }
        t1Cont?.resume(returning: Int32(0))
        let r1 = await t1.value
        let r2 = await t2.value
        let r3 = await t3.value
        XCTAssertEqual(r1 as? ProviderError, .cancelled)
        let results = [r2, r3]
        XCTAssertEqual(results.filter { $0 == nil }.count, 1, "Exactly one of t2/t3 must succeed, got \(results)")
        XCTAssertEqual(results.filter { ($0 as? ProviderError) == .cancelled }.count, 1, "Exactly one of t2/t3 must be cancelled, got \(results)")
        XCTAssertEqual(state.withLock { $0.maxConcurrent }, 1)
        XCTAssertEqual(state.withLock { $0.inFlight }, 0)
        await cBackend.invalidateSession()

        // Subcase 3 (B10): Out-of-range resetsAt ("1e30" / 1e30) returns nil and fails closed without trapping.
        XCTAssertNil(ClaudeCodeStreamProtocol.parseRetryAfterSeconds(from: "1e30", now: t0))
        XCTAssertNil(ClaudeCodeStreamProtocol.parseRetryAfterSeconds(from: NSNumber(value: 1e30), now: t0))
        for resetsJSON in ["\"1e30\"", "1e30"] {
            let (root3, dirs3) = try makeDirs()
            defer { try? FileManager.default.removeItem(at: root3) }
            let fakeBin3 = root3.appendingPathComponent("claude-official")
            try Data("#!/bin/sh\n".utf8).write(to: fakeBin3)
            let overflowLauncher = ScriptedClaudeLauncher { cfg in
                if cfg.arguments == ["auth", "status"] {
                    return ScriptedClaudeSubprocess(exitCode: 0, immediateLines: [#"{"loggedIn":true,"authMethod":"claude.ai","apiKeySource":"none"}"#])
                }
                return ScriptedClaudeSubprocess(onWrite: { _, proc in
                    proc.emit(Self.validInit)
                    proc.emit("{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\",\"resetsAt\":\(resetsJSON)}}")
                    proc.finish()
                })
            }
            let overflowBackend = ClaudeCodeHostBackend(configuration: makeEndpoint(), binaryVerifier: ValidClaudeVerifier(binaryPath: fakeBin3.path), launcher: overflowLauncher, directories: dirs3, now: { t0 })
            let overflowProbe = await overflowBackend.probeReadiness()
            XCTAssertEqual(overflowProbe, .quotaOrRateLimited(retryAfterSeconds: nil), "Expected nil retryAfterSeconds for resetsAt \(resetsJSON)")
            await overflowBackend.invalidateSession()
        }
    }
}
