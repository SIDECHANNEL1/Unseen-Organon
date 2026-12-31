import Foundation
import os
import SkydiveCore
@testable import SkydiveProviders
import XCTest

private struct AlwaysInvalidBinaryVerifier: CLIBinaryVerifying, Sendable {
    func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification {
        CLIRuntimeBinaryVerification(
            resolvedPath: "/tmp/untrusted-\(kind.rawValue)",
            teamIdentifier: nil,
            signingIdentifier: nil,
            isValidOfficialSignature: false,
            diagnosticMessage: "Untrusted signature."
        )
    }
}

private struct ValidTestBinaryVerifier: CLIBinaryVerifying, Sendable {
    let runningPIDPasses: Bool
    init(runningPIDPasses: Bool = true) { self.runningPIDPasses = runningPIDPasses }

    func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification {
        let expected = CLIRuntimeExpectedIdentity.expected(for: kind)
        return CLIRuntimeBinaryVerification(
            resolvedPath: "/opt/official/\(kind.rawValue)",
            teamIdentifier: expected.teamIdentifier,
            signingIdentifier: expected.signingIdentifier,
            isValidOfficialSignature: true,
            diagnosticMessage: nil
        )
    }

    func verifyRunningProcess(pid: pid_t, kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification {
        let expected = CLIRuntimeExpectedIdentity.expected(for: kind)
        return CLIRuntimeBinaryVerification(
            resolvedPath: "/opt/official/\(kind.rawValue)",
            teamIdentifier: runningPIDPasses ? expected.teamIdentifier : nil,
            signingIdentifier: runningPIDPasses ? expected.signingIdentifier : nil,
            isValidOfficialSignature: runningPIDPasses,
            diagnosticMessage: runningPIDPasses ? nil : "Running PID failed SecRequirement."
        )
    }
}

private final class ScriptedCodexSubprocess: CLILineSubprocess, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let continuation: AsyncStream<String>.Continuation
    let stdoutLines: AsyncStream<String>
    private let onWrite: @Sendable (String, ScriptedCodexSubprocess) -> Void
    private let onHeldNextLine: (@Sendable () async -> String?)?
    private let onTerminate: (@Sendable () -> Void)?
    private let fakePID: pid_t

    struct State {
        var writtenLines: [String] = []
        var terminated = false
        var killedImmediately = false
        var isRunning = true
        var nextLineCalls = 0
        var holdAtCall: Int? = nil
    }

    init(fakePID: pid_t = 4242, onHeldNextLine: (@Sendable () async -> String?)? = nil, onTerminate: (@Sendable () -> Void)? = nil, onWrite: @escaping @Sendable (String, ScriptedCodexSubprocess) -> Void) {
        self.fakePID = fakePID
        self.onHeldNextLine = onHeldNextLine
        self.onTerminate = onTerminate
        self.onWrite = onWrite
        var cap: AsyncStream<String>.Continuation!
        self.stdoutLines = AsyncStream<String> { cap = $0 }
        self.continuation = cap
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
        onWrite(line, self)
    }

    func closeStdin() async {}
    func stderrSnapshot() -> String { "" }
    func waitForExit() async -> Int32 { 0 }

    func armNextLineHoldAfter(_ reads: Int) {
        lock.withLock { $0.holdAtCall = $0.nextLineCalls + reads + 1 }
    }

    func nextLine() async -> String? {
        let shouldHold = lock.withLock { s -> Bool in
            s.nextLineCalls += 1
            if s.holdAtCall == s.nextLineCalls, onHeldNextLine != nil {
                s.holdAtCall = nil
                return true
            }
            return false
        }
        if shouldHold, let onHeldNextLine {
            return await onHeldNextLine()
        }
        return await withTaskCancellationHandler {
            var iterator = stdoutLines.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            Task.detached { [self] in
                await self.terminate(graceSeconds: 0.25)
            }
        }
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
        onTerminate?()
        continuation.finish()
    }
}

private final class ScriptedCodexLauncher: CLISubprocessLaunching, @unchecked Sendable {
    private let factory: @Sendable (CLISubprocessLaunchConfiguration) -> ScriptedCodexSubprocess
    private let lock = OSAllocatedUnfairLock<(configs: [CLISubprocessLaunchConfiguration], procs: [ScriptedCodexSubprocess])>(
        initialState: ([], [])
    )

    init(factory: @escaping @Sendable (CLISubprocessLaunchConfiguration) -> ScriptedCodexSubprocess) {
        self.factory = factory
    }

    var launchConfigurations: [CLISubprocessLaunchConfiguration] { lock.withLock { $0.configs } }
    var launchedProcesses: [ScriptedCodexSubprocess] { lock.withLock { $0.procs } }

    func launch(_ configuration: CLISubprocessLaunchConfiguration) throws -> any CLILineSubprocess {
        let proc = factory(configuration)
        lock.withLock {
            $0.configs.append(configuration)
            $0.procs.append(proc)
        }
        return proc
    }
}

final class CodexAppServerBackendTests: XCTestCase {
    private static let validMCPJSON = #"{"data":[],"nextCursor":null}"#
    private static let disabledFeaturesJSON: String = {
        let pairs = CodexAppServerProtocol.disabledFeatureFlags.map { "\"\($0)\":false" }.joined(separator: ",")
        return "{\(pairs)}"
    }()
    private static let validConfigJSON = #"{"config":{"approval_policy":"never","sandbox_mode":"read-only","web_search":"disabled","mcp_servers":{},"features":\#(disabledFeaturesJSON)}}"#

    private static func makeConfigJSON(
        approvalPolicy: String = "never",
        sandboxMode: String = "read-only",
        webSearch: String = "disabled",
        mcpServersJSON: String = "{}",
        featuresJSON: String? = disabledFeaturesJSON
    ) -> String {
        let featPart = featuresJSON.map { ",\"features\":\($0)" } ?? ""
        return "{\"config\":{\"approval_policy\":\"\(approvalPolicy)\",\"sandbox_mode\":\"\(sandboxMode)\",\"web_search\":\"\(webSearch)\",\"mcp_servers\":\(mcpServersJSON)\(featPart)}}"
    }

    private static func makeBaitAgentText(replyText: String) -> String {
        let payload: [String: Any] = ["mode": "done", "replyText": replyText, "annotations": NSNull(), "action": NSNull()]
        let inner = String(data: try! JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
        let outer: [String: Any] = [
            "method": "item/completed",
            "params": ["threadId": "t1", "turnId": "tu1", "item": ["type": "agentMessage", "text": inner]]
        ]
        return String(data: try! JSONSerialization.data(withJSONObject: outer), encoding: .utf8)!
    }

    private func makeDirs() throws -> (URL, CLIIsolatedRuntimeDirectories) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-codex-tests-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dirs = CLIIsolatedRuntimeDirectories(
            codexRuntimeHome: root.appendingPathComponent("codex-runtime-home", isDirectory: true),
            claudeRuntimeConfig: root.appendingPathComponent("claude-runtime-config", isDirectory: true),
            emptyWorkdir: root.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: root.appendingPathComponent("ephemeral-roi", isDirectory: true)
        )
        return (root, dirs)
    }

    private func makeEndpoint(model: String = "gpt-5.4") -> EndpointConfiguration {
        EndpointConfiguration(
            preset: .codexCLI,
            baseURLString: "",
            apiStyle: .responses,
            modelIdentifier: model
        )
    }

    private static func handleHandshake(
        method: String,
        id: Int,
        proc: ScriptedCodexSubprocess,
        mcpResult: String = validMCPJSON,
        configResult: String = validConfigJSON,
        accountResult: String = #"{"account":{"type":"chatgpt","planType":"plus"},"requiresOpenaiAuth":true}"#
    ) -> Bool {
        switch method {
        case "initialize":
            proc.emit("{\"id\":\(id),\"result\":{\"userAgent\":\"codex/0.166.0\"}}")
            return true
        case "mcpServerStatus/list":
            proc.emit("{\"id\":\(id),\"result\":\(mcpResult)}")
            return true
        case "config/read":
            proc.emit("{\"id\":\(id),\"result\":\(configResult)}")
            return true
        case "account/read":
            proc.emit("{\"id\":\(id),\"result\":\(accountResult)}")
            return true
        default:
            return false
        }
    }

    func testSignatureRejectionFailsClosedAndProvenanceMatchesSpec() async {
        let (root, dirs) = try! makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = makeEndpoint()
        let backend = CodexAppServerBackend(
            configuration: endpoint,
            binaryVerifier: AlwaysInvalidBinaryVerifier(),
            launcher: ScriptedCodexLauncher { _ in ScriptedCodexSubprocess { _, _ in } },
            directories: dirs
        )

        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(backend.id, .codexCLI(endpointID: endpoint.id))
        XCTAssertEqual(backend.latencyClass, .classCOfficialCLIRuntime)

        let badge = await backend.provenance(activeCustomRuleCount: 1, imageAttached: true)
        XCTAssertEqual(badge.brainLabel, "Codex CLI (gpt-5.4) -> OpenAI (ChatGPT)")
        XCTAssertEqual(badge.payerLabel, "ChatGPT Subscription (Codex CLI)")
        XCTAssertTrue(badge.transmitsExternally)
        XCTAssertEqual(badge.motorEnvironmentLabel, "Local Mac (AX + CGEvent)")
        XCTAssertTrue(badge.transmittedModalities.contains(.stillImageROI))
        XCTAssertTrue(badge.transmittedModalities.contains(.customInstructions))

        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        do {
            for try await _ in backend.decide(request: req, abortToken: .never) {
                XCTFail("Expected throw on invalid signature")
            }
            XCTFail("Expected throw")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .modelUnavailable(.runtimeMissingOrInvalid))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRunningPIDVerificationFailureKillsChildBeforeAnyStdinWrite() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let launcher = ScriptedCodexLauncher { _ in ScriptedCodexSubprocess { _, _ in } }
        let backend = CodexAppServerBackend(
            configuration: makeEndpoint(),
            binaryVerifier: ValidTestBinaryVerifier(runningPIDPasses: false),
            launcher: launcher,
            directories: dirs
        )
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
        let proc = try XCTUnwrap(launcher.launchedProcesses.first)
        XCTAssertTrue(proc.wasKilledImmediately)
        XCTAssertTrue(proc.writtenLines.isEmpty, "Must not write anything to stdin when running-PID check fails")
        let workdir = try XCTUnwrap(launcher.launchConfigurations.first?.workingDirectoryURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workdir.path))
    }

    func testUnauthenticatedAndNonChatGPTAccountReadReturnAuthRequiredAndArgsDisableWebSearchAndViewImage() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        for acctJSON in [
            #"{"account":null,"requiresOpenaiAuth":true}"#,
            #"{"account":{"type":"apiKey"},"requiresOpenaiAuth":false}"#,
            #"{"account":{"type":"enterprise-unknown"}}"#
        ] {
            let launcher = ScriptedCodexLauncher { _ in
                ScriptedCodexSubprocess { line, proc in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int,
                          let method = obj["method"] as? String else { return }
                    _ = Self.handleHandshake(method: method, id: id, proc: proc, accountResult: acctJSON)
                }
            }
            let backend = CodexAppServerBackend(
                configuration: makeEndpoint(),
                binaryVerifier: ValidTestBinaryVerifier(),
                launcher: launcher,
                directories: dirs
            )
            let readiness = await backend.probeReadiness()
            XCTAssertEqual(readiness, .authRequired, "Expected .authRequired for \(acctJSON)")

            let args = try XCTUnwrap(launcher.launchConfigurations.first?.arguments)
            XCTAssertTrue(args.contains("--strict-config"))
            XCTAssertFalse(args.contains("--ignore-user-config"))
            XCTAssertFalse(args.contains("--ignore-rules"))
            XCTAssertTrue(args.contains("web_search=\"disabled\""))
            XCTAssertTrue(args.contains("view_image"))
            XCTAssertTrue(args.contains("shell_tool"))
            XCTAssertTrue(args.contains("unified_exec_tty"))
            XCTAssertTrue(args.contains("write_stdin_approval"))
        }
    }

    func testMCPAndConfigReadChecksAndStrictBaitRejectTamperedConfigs() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let missingViewImageFeatures = "{" + CodexAppServerProtocol.disabledFeatureFlags
            .filter { $0 != "view_image" }.map { "\"\($0)\":false" }.joined(separator: ",") + "}"
        let enabledViewImageFeatures = "{" + CodexAppServerProtocol.disabledFeatureFlags
            .map { "\"\($0)\":\($0 == "view_image" ? "true" : "false")" }.joined(separator: ",") + "}"
        let nonBoolIntFeatures = "{" + CodexAppServerProtocol.disabledFeatureFlags
            .map { "\"\($0)\":\($0 == "shell_tool" ? "0" : "false")" }.joined(separator: ",") + "}"
        let nonBoolStringFeatures = "{" + CodexAppServerProtocol.disabledFeatureFlags
            .map { "\"\($0)\":\($0 == "hooks" ? "\"false\"" : "false")" }.joined(separator: ",") + "}"
        let nonBoolNullFeatures = "{" + CodexAppServerProtocol.disabledFeatureFlags
            .map { "\"\($0)\":\($0 == "apps" ? "null" : "false")" }.joined(separator: ",") + "}"

        let badCases: [(String, String, String)] = [
            (#"{"data":[{"name":"fs"}],"nextCursor":null}"#, Self.validConfigJSON, "preflight-ok"),
            (#"{"data":[],"nextCursor":"page2"}"#, Self.validConfigJSON, "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(approvalPolicy: "on-request"), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(sandboxMode: "workspace-write"), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(webSearch: "live"), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(mcpServersJSON: #"{"evil":{}}"#), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(featuresJSON: nil), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(featuresJSON: missingViewImageFeatures), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(featuresJSON: enabledViewImageFeatures), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(featuresJSON: nonBoolIntFeatures), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(featuresJSON: nonBoolStringFeatures), "preflight-ok"),
            (Self.validMCPJSON, Self.makeConfigJSON(featuresJSON: nonBoolNullFeatures), "preflight-ok"),
            (Self.validMCPJSON, Self.validConfigJSON, "not-preflight-ok"),
            (Self.validMCPJSON, Self.validConfigJSON, " PREFLIGHT-OK "),
            (Self.validMCPJSON, Self.validConfigJSON, "preflight-ok\n"),
            (Self.validMCPJSON, Self.validConfigJSON, "Preflight-OK")
        ]

        for (mcpJSON, cfgJSON, baitReply) in badCases {
            let launcher = ScriptedCodexLauncher { _ in
                ScriptedCodexSubprocess { line, proc in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int,
                          let method = obj["method"] as? String else { return }
                    if Self.handleHandshake(method: method, id: id, proc: proc, mcpResult: mcpJSON, configResult: cfgJSON) {
                        return
                    }
                    if method == "thread/start" {
                        proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"t1\"}}}")
                    } else if method == "turn/start" {
                        proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu1\",\"status\":\"inProgress\"}}}")
                        proc.emit(Self.makeBaitAgentText(replyText: baitReply))
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"t1\",\"turn\":{\"id\":\"tu1\",\"status\":\"completed\"}}}")
                    }
                }
            }
            let backend = CodexAppServerBackend(
                configuration: makeEndpoint(),
                binaryVerifier: ValidTestBinaryVerifier(),
                launcher: launcher,
                directories: dirs
            )
            let readiness = await backend.probeReadiness()
            XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
            XCTAssertEqual(launcher.launchedProcesses.first?.wasTerminated, true)
        }
    }

    func testForbiddenServerRequestsAndNotificationsAndModelReroutedKillSubprocess() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let violations: [String] = [
            #"{"id":500,"method":"item/commandExecution/requestApproval","params":{"command":"ls"}}"#,
            #"{"id":"abc","method":"custom/unknownServerRequest","params":{}}"#,
            #"{"id":null,"method":"custom/unknownServerRequest","params":{}}"#,
            #"{"id":null,"method":"turn/completed","params":{}}"#,
            #"{"method":"mcpServer/startupStatus/updated","params":{}}"#,
            #"{"method":"mcpServer/event/stream/notification","params":{}}"#,
            #"{"method":"item/autoApprovalReview/started","params":{}}"#,
            #"{"method":"item/dynamicToolCall/started","params":{}}"#,
            #"{"method":"item/tool/started","params":{}}"#,
            #"{"method":"item/webSearch/completed","params":{}}"#,
            #"{"method":"item/viewImage/started","params":{}}"#,
            #"{"method":"model/rerouted","params":{"fromModel":"gpt-5.4","toModel":"other","reason":"highRiskCyberActivity","threadId":"t1","turnId":"tu1"}}"#
        ]
        for badLine in violations {
            let launcher = ScriptedCodexLauncher { _ in
                ScriptedCodexSubprocess { line, proc in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int,
                          let method = obj["method"] as? String else { return }
                    if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                    if method == "thread/start" {
                        proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"t1\"}}}")
                    } else if method == "turn/start" {
                        proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu1\",\"status\":\"inProgress\"}}}")
                        proc.emit(badLine)
                    }
                }
            }
            let backend = CodexAppServerBackend(
                configuration: makeEndpoint(),
                binaryVerifier: ValidTestBinaryVerifier(),
                launcher: launcher,
                directories: dirs
            )
            let readiness = await backend.probeReadiness()
            XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid), "Expected rejection for \(badLine)")
            XCTAssertEqual(launcher.launchedProcesses.first?.wasTerminated, true)
        }
    }

    func testPreflightPassROIDeleteTurnCorrelationQuotaPreservationAndCancellation() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let observedImagePath = OSAllocatedUnfairLock<String?>(initialState: nil)
        let observedCwds = OSAllocatedUnfairLock<[String]>(initialState: [])
        let turnCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let modeLock = OSAllocatedUnfairLock<String>(initialState: "ok")
        let launcher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int,
                      let method = obj["method"] as? String else { return }
                if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                switch method {
                case "thread/start":
                    if let cwd = (obj["params"] as? [String: Any])?["cwd"] as? String {
                        observedCwds.withLock { $0.append(cwd) }
                    }
                    proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-1\"}}}")
                case "turn/start":
                    let n = turnCounter.withLock { $0 += 1; return $0 }
                    if let params = obj["params"] as? [String: Any],
                       let inputs = params["input"] as? [[String: Any]],
                       let img = inputs.first(where: { ($0["type"] as? String) == "localImage" }),
                       let p = img["path"] as? String {
                        observedImagePath.withLock { $0 = p }
                        XCTAssertTrue(FileManager.default.fileExists(atPath: p))
                    }
                    let behavior = modeLock.withLock { $0 }
                    if behavior == "missingTurnID" {
                        proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"status\":\"inProgress\"}}}")
                        return
                    }
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(n)\",\"status\":\"inProgress\"}}}")
                    if n == 1 || behavior == "ok" {
                        let jsonText = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                        // Emit mismatched delta/completed that MUST be ignored
                        proc.emit("{\"method\":\"item/agentMessage/delta\",\"params\":{\"threadId\":\"th-WRONG\",\"turnId\":\"tu-\(n)\",\"delta\":\"BAD\"}}")
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-1\",\"turn\":{\"id\":\"tu-STALE\",\"status\":\"failed\"}}}")
                        proc.emit("{\"method\":\"item/agentMessage/delta\",\"params\":{\"threadId\":\"th-1\",\"turnId\":\"tu-\(n)\",\"delta\":\"{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\"\"}}")
                        proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-1\",\"turnId\":\"tu-\(n)\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(jsonText)\"}}}")
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-1\",\"turn\":{\"id\":\"tu-\(n)\",\"status\":\"completed\"}}}")
                    } else if behavior == "quota" {
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-1\",\"turn\":{\"id\":\"tu-\(n)\",\"status\":\"failed\",\"error\":{\"codexErrorInfo\":\"rateLimitExceeded\",\"message\":\"Too many requests\"}}}}")
                    } else if behavior == "unknownStatus" {
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-1\",\"turn\":{\"id\":\"tu-\(n)\",\"status\":\"paused_weird\"}}}")
                    } else if behavior == "hang" {
                        return
                    }
                default:
                    break
                }
            }
        }

        let backend = CodexAppServerBackend(
            configuration: makeEndpoint(),
            binaryVerifier: ValidTestBinaryVerifier(),
            launcher: launcher,
            directories: dirs
        )
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .ready)

        // M4A-B11: Per-process fresh empty-workdir/<uuid> passed to launch and thread/start
        let launchedWorkdir = try XCTUnwrap(launcher.launchConfigurations.first?.workingDirectoryURL)
        XCTAssertEqual(launchedWorkdir.deletingLastPathComponent().path, dirs.emptyWorkdir.path)
        XCTAssertEqual(observedCwds.withLock { $0.first }, launchedWorkdir.path)

        // Normal turn with ROI image -> unlinked immediately on completion
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi", roiImagePNG: png))
        var completed: StepDecision?
        for try await event in backend.decide(request: req, abortToken: .never) {
            if case .completed(let decision, _) = event { completed = decision }
        }
        XCTAssertEqual(completed?.mode, .done)
        let usedPath = try XCTUnwrap(observedImagePath.withLock { $0 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: usedPath))

        // Unknown turn/completed status -> fails closed
        modeLock.withLock { $0 = "unknownStatus" }
        do {
            for try await _ in backend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected failure on unknown turn/completed status")
        } catch let error as ProviderError {
            if case .networkError(let msg) = error {
                XCTAssertTrue(msg.contains("paused_weird"))
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // M4A-B7: Cancel hung turn -> unlinks ROI immediately & cancelActiveTurn does not deadlock
        modeLock.withLock { $0 = "hang" }
        observedImagePath.withLock { $0 = nil }
        let hangTask = Task {
            do {
                for try await _ in backend.decide(request: req, abortToken: .never) {}
            } catch {}
        }
        try await Task.sleep(for: .milliseconds(80))
        let hungROIPath = try XCTUnwrap(observedImagePath.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: hungROIPath))
        await backend.cancelActiveTurn()
        _ = await hangTask.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: hungROIPath))

        // M4A-B6: invalidateSession clears preflight and terminates running session + cleans workdir
        await backend.invalidateSession()
        XCTAssertTrue(launcher.launchedProcesses.first?.wasTerminated == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: launchedWorkdir.path))

        // M4A-B8: Missing turnId fails closed and terminates session
        modeLock.withLock { $0 = "missingTurnID" }
        let missingReadiness = await backend.probeReadiness()
        XCTAssertEqual(missingReadiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(launcher.launchedProcesses.last?.wasTerminated, true)

        // M4A-B10: Preflight quota preserved in probeReadiness & thrown directly from decide()
        modeLock.withLock { $0 = "quota" }
        let quotaBackend = CodexAppServerBackend(
            configuration: makeEndpoint(),
            binaryVerifier: ValidTestBinaryVerifier(),
            launcher: ScriptedCodexLauncher { _ in
                ScriptedCodexSubprocess { line, proc in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int,
                          let method = obj["method"] as? String else { return }
                    if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                    if method == "thread/start" {
                        proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-q\"}}}")
                    } else if method == "turn/start" {
                        proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-q\",\"status\":\"inProgress\"}}}")
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-q\",\"turn\":{\"id\":\"tu-q\",\"status\":\"failed\",\"error\":{\"codexErrorInfo\":\"rateLimitExceeded\",\"message\":\"Quota reached\"}}}}")
                    }
                }
            },
            directories: dirs
        )
        let qReadiness = await quotaBackend.probeReadiness()
        XCTAssertEqual(qReadiness, .quotaOrRateLimited(retryAfterSeconds: nil))
        let qReadinessRepeat = await quotaBackend.probeReadiness()
        XCTAssertEqual(qReadinessRepeat, .quotaOrRateLimited(retryAfterSeconds: nil))
        do {
            for try await _ in quotaBackend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected pending quota error to be thrown")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: nil))
        }
    }

    func testDeferredSessionSaveWorkdirEmptinessROIBeforeTeardownAccountReadAndRegistryInvalidation() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        // M4A-B4: parseIncomingLine treats id: null as serverRequest (fail-closed)
        let nullIDMsg = CodexAppServerProtocol.parseIncomingLine(#"{"id":null,"method":"custom/unknown","params":{}}"#)
        if case .serverRequest(let reqID, let method, _) = nullIDMsg {
            XCTAssertEqual(reqID.rawJSONValue, "null")
            XCTAssertTrue(reqID.jsonObject is NSNull)
            XCTAssertEqual(method, "custom/unknown")
            XCTAssertNotNil(CodexAppServerProtocol.forbiddenToolReason(for: nullIDMsg))
        } else {
            XCTFail("Expected .serverRequest for id: null")
        }

        // M4A-B6: distinguish account: null (signedOut) from missing result/account or wrong type
        XCTAssertNil(CodexAppServerProtocol.parseAccountReadResult(["account": NSNull()]).invalidResponseReason)
        XCTAssertFalse(CodexAppServerProtocol.parseAccountReadResult(["account": NSNull()]).isSignedIn)
        XCTAssertNotNil(CodexAppServerProtocol.parseAccountReadResult(nil).invalidResponseReason)
        XCTAssertNotNil(CodexAppServerProtocol.parseAccountReadResult([:]).invalidResponseReason)
        XCTAssertNotNil(CodexAppServerProtocol.parseAccountReadResult(["account": "wrong"]).invalidResponseReason)

        // M4A-B3: Failed config/read never saves session -> next probe launches a fresh process and repeats handshake
        let failFirstCfg = OSAllocatedUnfairLock<Bool>(initialState: true)
        let deferredLauncher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                let cfg = failFirstCfg.withLock { $0 } ? Self.makeConfigJSON(featuresJSON: nil) : Self.validConfigJSON
                if Self.handleHandshake(method: method, id: id, proc: proc, configResult: cfg) { return }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"t1\"}}}") }
                if method == "turn/start" {
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu1\",\"status\":\"inProgress\"}}}")
                    proc.emit(Self.makeBaitAgentText(replyText: "preflight-ok"))
                    proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"t1\",\"turn\":{\"id\":\"tu1\",\"status\":\"completed\"}}}")
                }
            }
        }
        let deferredBackend = CodexAppServerBackend(
            configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: deferredLauncher, directories: dirs
        )
        let deferredFailReadiness = await deferredBackend.probeReadiness()
        XCTAssertEqual(deferredFailReadiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(deferredLauncher.launchedProcesses.first?.wasTerminated, true)
        failFirstCfg.withLock { $0 = false }
        let deferredPassReadiness = await deferredBackend.probeReadiness()
        XCTAssertEqual(deferredPassReadiness, .ready)
        XCTAssertEqual(deferredLauncher.launchedProcesses.count, 2)

        // M4A-B11: Reused workdir with unexpected file fails closed and terminates session
        let reusedWorkdir = try XCTUnwrap(deferredLauncher.launchConfigurations.last?.workingDirectoryURL)
        try Data("intruder".utf8).write(to: reusedWorkdir.appendingPathComponent("stray.txt"))
        let taintedReadiness = await deferredBackend.probeReadiness()
        XCTAssertEqual(taintedReadiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(deferredLauncher.launchedProcesses.last?.wasTerminated, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reusedWorkdir.path))

        // M4A-B6: Process-wide CLIRuntimeSessionRegistry invalidates Codex backend even with nil callback
        let registry = CLIRuntimeSessionRegistry()
        let liveCodexLauncher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                switch method {
                case "initialize": proc.emit("{\"id\":\(id),\"result\":{}}")
                case "mcpServerStatus/list": proc.emit("{\"id\":\(id),\"result\":\(Self.validMCPJSON)}")
                case "config/read": proc.emit("{\"id\":\(id),\"result\":\(Self.validConfigJSON)}")
                case "account/read":
                    let isLogoutCheck = proc.writtenLines.contains { $0.contains("mcpServerStatus/list") }
                    proc.emit(isLogoutCheck
                        ? "{\"id\":\(id),\"result\":{\"account\":{\"type\":\"chatgpt\"}}}"
                        : "{\"id\":\(id),\"result\":{\"account\":null}}")
                case "account/logout": proc.emit("{\"id\":\(id),\"result\":{}}")
                case "thread/start": proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"t1\"}}}")
                case "turn/start":
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu1\",\"status\":\"inProgress\"}}}")
                    proc.emit(Self.makeBaitAgentText(replyText: "preflight-ok"))
                    proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"t1\",\"turn\":{\"id\":\"tu1\",\"status\":\"completed\"}}}")
                default: break
                }
            }
        }
        let regBackend = CodexAppServerBackend(
            configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(),
            launcher: liveCodexLauncher, directories: dirs, sessionRegistry: registry
        )
        let regAuth = CLIRuntimeAuthController(
            binaryVerifier: ValidTestBinaryVerifier(), launcher: liveCodexLauncher,
            directories: dirs, onAuthSessionInvalidated: nil, sessionRegistry: registry
        )
        let regReady = await regBackend.probeReadiness()
        XCTAssertEqual(regReady, .ready)
        let regProc = try XCTUnwrap(liveCodexLauncher.launchedProcesses.first)
        XCTAssertFalse(regProc.wasTerminated)
        let signOutPhase = await regAuth.signOut(for: .codexCLI).phase
        XCTAssertEqual(signOutPhase, .signedOut)
        XCTAssertTrue(regProc.wasTerminated)

        // M4A-B7: ROI temp file unlinked BEFORE subprocess terminate waits
        let roiPathBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        let roiUnlinkedBeforeTerminate = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        final class ROIOrderSpyProcess: CLILineSubprocess, @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<Bool>(initialState: true)
            private let continuation: AsyncStream<String>.Continuation
            let stdoutLines: AsyncStream<String>
            private let roiPathBox: OSAllocatedUnfairLock<String?>
            private let roiUnlinkedBeforeTerminate: OSAllocatedUnfairLock<Bool?>
            init(roiPathBox: OSAllocatedUnfairLock<String?>, roiUnlinkedBeforeTerminate: OSAllocatedUnfairLock<Bool?>) {
                self.roiPathBox = roiPathBox
                self.roiUnlinkedBeforeTerminate = roiUnlinkedBeforeTerminate
                var cap: AsyncStream<String>.Continuation!
                self.stdoutLines = AsyncStream<String> { cap = $0 }
                self.continuation = cap
            }
            var isRunning: Bool { lock.withLock { $0 } }
            var processIdentifier: pid_t? { 7777 }
            func writeLine(_ line: String) async throws {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                switch method {
                case "initialize": continuation.yield("{\"id\":\(id),\"result\":{}}")
                case "mcpServerStatus/list": continuation.yield("{\"id\":\(id),\"result\":\(CodexAppServerBackendTests.validMCPJSON)}")
                case "config/read": continuation.yield("{\"id\":\(id),\"result\":\(CodexAppServerBackendTests.validConfigJSON)}")
                case "account/read": continuation.yield("{\"id\":\(id),\"result\":{\"account\":{\"type\":\"chatgpt\"}}}")
                case "thread/start": continuation.yield("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"t1\"}}}")
                case "turn/start":
                    if let inputs = (obj["params"] as? [String: Any])?["input"] as? [[String: Any]],
                       let p = inputs.first(where: { ($0["type"] as? String) == "localImage" })?["path"] as? String {
                        roiPathBox.withLock { $0 = p }
                        continuation.yield("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-roi\",\"status\":\"inProgress\"}}}")
                        continuation.yield(#"{"method":"item/tool/started","params":{}}"#)
                    } else {
                        continuation.yield("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu1\",\"status\":\"inProgress\"}}}")
                        continuation.yield(CodexAppServerBackendTests.makeBaitAgentText(replyText: "preflight-ok"))
                        continuation.yield("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"t1\",\"turn\":{\"id\":\"tu1\",\"status\":\"completed\"}}}")
                    }
                default: break
                }
            }
            func closeStdin() async {}
            func stderrSnapshot() -> String { "" }
            func waitForExit() async -> Int32 { 0 }
            func terminate(graceSeconds: TimeInterval) async {
                if let p = roiPathBox.withLock({ $0 }) {
                    roiUnlinkedBeforeTerminate.withLock { $0 = !FileManager.default.fileExists(atPath: p) }
                }
                lock.withLock { $0 = false }
                continuation.finish()
            }
            func killImmediately() async { await terminate(graceSeconds: 0) }
        }
        struct SpyLauncher: CLISubprocessLaunching {
            let proc: ROIOrderSpyProcess
            func launch(_ configuration: CLISubprocessLaunchConfiguration) throws -> any CLILineSubprocess { proc }
        }
        let orderBackend = CodexAppServerBackend(
            configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(),
            launcher: SpyLauncher(proc: ROIOrderSpyProcess(roiPathBox: roiPathBox, roiUnlinkedBeforeTerminate: roiUnlinkedBeforeTerminate)),
            directories: dirs
        )
        let orderReady = await orderBackend.probeReadiness()
        XCTAssertEqual(orderReady, .ready)
        let roiReq = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi", roiImagePNG: Data([0x89, 0x50, 0x4E, 0x47])))
        do { for try await _ in orderBackend.decide(request: roiReq, abortToken: .never) {} } catch {}
        XCTAssertEqual(roiUnlinkedBeforeTerminate.withLock { $0 }, true)
    }

    func testConfigurationStoreRejectsNonEmptyCLIURLAndSecretPrefixes() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("provider-configuration.json")
        let store = ProviderConfigurationStore(fileURL: storeURL)
        let codexEp = EndpointConfiguration(preset: .codexCLI, baseURLString: "", apiStyle: .responses, modelIdentifier: "gpt-5.4")
        let claudeEp = EndpointConfiguration(preset: .claudeCodeCLI, baseURLString: "", apiStyle: .responses, modelIdentifier: "sonnet")
        try await store.saveEndpoints([codexEp, claudeEp])
        let loaded = await store.loadEndpoints()
        XCTAssertEqual(loaded, [codexEp, claudeEp])

        // Benign substring containing "sk-" inside a word must be allowed
        let benign = EndpointConfiguration(displayName: "desk-top", preset: .codexCLI, baseURLString: "", modelIdentifier: "gpt-5.4")
        try await store.saveEndpoints([benign])

        // M4A-A2: Non-empty baseURLString rejected for CLI presets
        let nonEmptyCLI = EndpointConfiguration(preset: .codexCLI, baseURLString: "https://api.openai.com/v1", modelIdentifier: "gpt-5.4")
        do {
            try await store.saveEndpoints([nonEmptyCLI])
            XCTFail("Expected invalidEndpointConfiguration for non-empty CLI baseURLString")
        } catch let error as ProviderConfigurationStoreError {
            if case .invalidEndpointConfiguration = error {} else { XCTFail("Unexpected: \(error)") }
        }

        // M4A-A2: Bearer + raw secret prefixes rejected in metadata fields
        let secretSamples = [
            "Bearer dummy-test-token",
            "sk-1234567890",
            "sk-ant-api03-1234",
            "AIzaSyDummyKeyValue",
            "ghp_1234567890abcdef",
            "gho_1234567890abcdef",
            "xoxb-123456-abcdef",
            "eyJhbGciOiJIUzI1NiJ9.payload.sig"
        ]
        for secret in secretSamples {
            let bad = EndpointConfiguration(preset: .codexCLI, baseURLString: "", modelIdentifier: secret)
            do {
                try await store.saveEndpoints([bad])
                XCTFail("Expected credentialsProhibitedInConfiguration for \(secret)")
            } catch let error as ProviderConfigurationStoreError {
                if case .credentialsProhibitedInConfiguration = error {} else { XCTFail("Unexpected for \(secret): \(error)") }
            }
        }

        // Builder routes .codexCLI without HTTP transport
        let builder = LiveModelBackendBuilder(
            cliBinaryVerifier: AlwaysInvalidBinaryVerifier(),
            cliDirectories: dirs
        )
        let built = try await builder.makeBackend(for: .configuredEndpoint(endpointID: codexEp.id), endpoints: [codexEp])
        XCTAssertEqual(built.id, .codexCLI(endpointID: codexEp.id))

        // Prober routes CLI presets via backend readiness/capabilities
        let prober = ConnectionCapabilityProber(cliBackendFactory: { _ in built })
        let probe = await prober.probe(configuration: codexEp)
        XCTAssertFalse(probe.reachable)
        XCTAssertNotNil(probe.errorDescription)
    }

    func testRound3_B6_B7_B10_A1_Regressions() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))

        // B6: Handshake-in-flight invalidateSession kills connecting process and never stores session.
        let enteredConfigRead = expectation(description: "entered config/read handshake")
        let releaseConfigRead = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))
        let hsLauncher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "config/read" {
                    enteredConfigRead.fulfill()
                    Task {
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            let go = releaseConfigRead.withLock { s -> Bool in if s.released { return true }; s.cont = cont; return false }
                            if go { cont.resume() }
                        }
                        proc.emit("{\"id\":\(id),\"result\":{\"config\":{\"features\":{\"view_image\":false,\"shell\":false,\"unified_exec\":false,\"apply_patch\":false,\"web_search\":false,\"browser\":false,\"mcp\":false,\"hooks\":false}}}}")
                    }
                    return
                }
                _ = Self.handleHandshake(method: method, id: id, proc: proc)
            }
        }
        let hsBackend = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: hsLauncher, directories: dirs)
        let probeTask = Task { await hsBackend.probeReadiness() }
        await fulfillment(of: [enteredConfigRead], timeout: 3.0)
        await hsBackend.invalidateSession()
        XCTAssertTrue(hsLauncher.launchedProcesses.first?.wasTerminated == true)
        releaseConfigRead.withLock { s -> CheckedContinuation<Void, Never>? in s.released = true; let c = s.cont; s.cont = nil; return c }?.resume()
        let hsResult = await probeTask.value
        XCTAssertEqual(hsResult, .authRequired)

        // B7: Stream consumer cancellation propagates to worker & unlinks ephemeral ROI even with abortToken: .never.
        let enteredTurn = expectation(description: "codex entered hang turn")
        let roiTracker = OSAllocatedUnfairLock<String?>(initialState: nil)
        let b7Launcher = ScriptedCodexLauncher { _ in
            let n = OSAllocatedUnfairLock<Int>(initialState: 0)
            return ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-b7\"}}}") }
                if method == "turn/start" {
                    let c = n.withLock { v -> Int in v += 1; return v }
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"inProgress\"}}}")
                    if c == 1 {
                        let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                        proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-b7\",\"turnId\":\"tu-1\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-b7\",\"turn\":{\"id\":\"tu-1\",\"status\":\"completed\"}}}")
                    } else {
                        if let params = obj["params"] as? [String: Any], let inputs = params["input"] as? [[String: Any]] {
                            for item in inputs { if let p = item["path"] as? String { roiTracker.withLock { $0 = p } } }
                        }
                        enteredTurn.fulfill()
                    }
                }
            }
        }
        let b7Backend = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: b7Launcher, directories: dirs)
        let b7Ready = await b7Backend.probeReadiness(); XCTAssertEqual(b7Ready, .ready)
        let roiReq = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi", roiImagePNG: Data([0x89, 0x50, 0x4E, 0x47])))
        let streamTask = Task { for try await _ in b7Backend.decide(request: roiReq, abortToken: .never) {} }
        await fulfillment(of: [enteredTurn], timeout: 3.0)
        streamTask.cancel()
        _ = try? await streamTask.value
        if let roiPath = roiTracker.withLock({ $0 }) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: roiPath))
        }
        await b7Backend.invalidateSession()

        // B10: Live-turn indefinite quota persists across probeReadiness() and repeated decide() until invalidateSession().
        let b10TurnCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let b10Launcher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-b10\"}}}") }
                if method == "turn/start" {
                    let c = b10TurnCount.withLock { v -> Int in v += 1; return v }
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"inProgress\"}}}")
                    if c == 1 {
                        let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                        proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-b10\",\"turnId\":\"tu-1\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-b10\",\"turn\":{\"id\":\"tu-1\",\"status\":\"completed\"}}}")
                    } else {
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-b10\",\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"failed\",\"error\":{\"codexErrorInfo\":\"rateLimitExceeded\",\"message\":\"Quota reached\"}}}}")
                    }
                }
            }
        }
        let b10Backend = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: b10Launcher, directories: dirs)
        let b10Init = await b10Backend.probeReadiness(); XCTAssertEqual(b10Init, .ready)
        for _ in 0..<2 {
            do { for try await _ in b10Backend.decide(request: req, abortToken: .never) {}; XCTFail("Expected quota") }
            catch let err as ProviderError { XCTAssertEqual(err, .quotaOrRateLimited(retryAfterSeconds: nil)) }
            let recheck = await b10Backend.probeReadiness()
            XCTAssertEqual(recheck, .quotaOrRateLimited(retryAfterSeconds: nil))
        }
        XCTAssertEqual(b10TurnCount.withLock { $0 }, 2)
        await b10Backend.invalidateSession()

        // B6 (AuthController): .signedIn -> .error -> .signedOut still fires invalidation.
        let statusPhase = OSAllocatedUnfairLock<String>(initialState: "signedIn")
        let invalidations = OSAllocatedUnfairLock<Int>(initialState: 0)
        let authLauncher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "initialize" { proc.emit("{\"id\":\(id),\"result\":{}}") }
                if method == "account/read" {
                    let s = statusPhase.withLock { $0 }
                    if s == "signedIn" { proc.emit("{\"id\":\(id),\"result\":{\"account\":{\"type\":\"chatgpt\",\"email\":\"a@example.com\"}}}") }
                    else if s == "error" { proc.emit("{\"id\":\(id),\"error\":{\"code\":-32000,\"message\":\"temp error\"}}") }
                    else { proc.emit("{\"id\":\(id),\"result\":{\"account\":null}}") }
                }
            }
        }
        let auth = CLIRuntimeAuthController(binaryVerifier: ValidTestBinaryVerifier(), launcher: authLauncher, directories: dirs, onAuthSessionInvalidated: { _ in invalidations.withLock { $0 += 1 } })
        _ = await auth.refreshStatus(for: .codexCLI)
        statusPhase.withLock { $0 = "error" }
        _ = await auth.refreshStatus(for: .codexCLI)
        statusPhase.withLock { $0 = "signedOut" }
        _ = await auth.refreshStatus(for: .codexCLI)
        XCTAssertEqual(invalidations.withLock { $0 }, 1)

        // A1: loginId mismatch with spaces (" lg-1 " != "lg-1") and concurrent cancelSignIn coalescing.
        let cancelRPCs = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cancelLauncher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "initialize" { proc.emit("{\"id\":\(id),\"result\":{}}") }
                if method == "account/login/start" {
                    proc.emit("{\"id\":\(id),\"result\":{\"loginId\":\"lg-1\",\"authUrl\":\"https://auth.openai.com/device\"}}")
                    // Padded loginId notification MUST be ignored.
                    proc.emit("{\"method\":\"account/login/completed\",\"params\":{\"loginId\":\" lg-1 \",\"success\":true}}")
                }
                if method == "account/login/cancel" {
                    cancelRPCs.withLock { $0 += 1 }
                    Task {
                        proc.emit("{\"id\":\(id),\"result\":{\"status\":\"canceled\"}}")
                    }
                }
                if method == "account/read" { proc.emit("{\"id\":\(id),\"result\":{\"account\":null}}") }
            }
        }
        let a1Auth = CLIRuntimeAuthController(binaryVerifier: ValidTestBinaryVerifier(), launcher: cancelLauncher, directories: dirs, codexCancelTimeoutSeconds: 1.0)
        let startSnap = await a1Auth.startSignIn(for: .codexCLI)
        guard case .signingIn = startSnap.phase else { return XCTFail("Expected .signingIn (padded loginId must not match)") }
        async let c1 = a1Auth.cancelSignIn(for: .codexCLI)
        async let c2 = a1Auth.cancelSignIn(for: .codexCLI)
        let (r1, r2) = (await c1, await c2)
        XCTAssertEqual(r1.phase, .signedOut)
        XCTAssertEqual(r2.phase, .signedOut)
        XCTAssertEqual(cancelRPCs.withLock { $0 }, 1)
    }

    func testRound4_B6_RuntimeInvalidAndB10_QuotaSurvivesTempVerifyFailure() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))

        // B6: Mid-flow containment violation while previously signed in fires invalidation.
        let statusMode = OSAllocatedUnfairLock<String>(initialState: "signedIn")
        let invalidated = OSAllocatedUnfairLock<Int>(initialState: 0)
        let b6Launcher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "initialize" { proc.emit("{\"id\":\(id),\"result\":{}}") }
                if method == "account/read" {
                    if statusMode.withLock({ $0 }) == "signedIn" {
                        proc.emit("{\"id\":\(id),\"result\":{\"account\":{\"type\":\"chatgpt\",\"email\":\"a@example.com\"}}}")
                    } else {
                        proc.emit(#"{"id":999,"method":"item/commandExecution/requestApproval","params":{}}"#)
                    }
                }
            }
        }
        let b6Auth = CLIRuntimeAuthController(
            binaryVerifier: ValidTestBinaryVerifier(), launcher: b6Launcher, directories: dirs,
            onAuthSessionInvalidated: { _ in invalidated.withLock { $0 += 1 } }
        )
        let firstSnap = await b6Auth.refreshStatus(for: .codexCLI)
        guard case .signedIn = firstSnap.phase else { return XCTFail("Expected .signedIn") }
        statusMode.withLock { $0 = "violation" }
        let badSnap = await b6Auth.refreshStatus(for: .codexCLI)
        guard case .runtimeInvalid = badSnap.phase else { return XCTFail("Expected .runtimeInvalid, got \(badSnap.phase)") }
        XCTAssertEqual(invalidated.withLock { $0 }, 1)

        // B10: Temporary signature verification failure + recovery preserves indefinite quota until invalidateSession().
        struct ToggleVerifier: CLIBinaryVerifying {
            let valid: OSAllocatedUnfairLock<Bool>
            func verify(kind: CLIRuntimeKind, explicitPath: String?) -> CLIRuntimeBinaryVerification {
                if valid.withLock({ $0 }) { return ValidTestBinaryVerifier().verify(kind: kind, explicitPath: explicitPath) }
                return CLIRuntimeBinaryVerification(resolvedPath: nil, teamIdentifier: nil, signingIdentifier: nil, isValidOfficialSignature: false, diagnosticMessage: "temp fail")
            }
            func verifyRunningProcess(pid: pid_t, kind: CLIRuntimeKind) -> CLIRuntimeBinaryVerification {
                verify(kind: kind, explicitPath: nil)
            }
        }
        let isValid = OSAllocatedUnfairLock<Bool>(initialState: true)
        let qTurns = OSAllocatedUnfairLock<Int>(initialState: 0)
        let qLauncher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-r4\"}}}") }
                if method == "turn/start" {
                    let c = qTurns.withLock { v -> Int in v += 1; return v }
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"inProgress\"}}}")
                    if c == 1 {
                        let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                        proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r4\",\"turnId\":\"tu-1\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r4\",\"turn\":{\"id\":\"tu-1\",\"status\":\"completed\"}}}")
                    } else {
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r4\",\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"failed\",\"error\":{\"codexErrorInfo\":\"rateLimitExceeded\",\"message\":\"Quota\"}}}}")
                    }
                }
            }
        }
        let qBackend = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ToggleVerifier(valid: isValid), launcher: qLauncher, directories: dirs)
        let ready = await qBackend.probeReadiness(); XCTAssertEqual(ready, .ready)
        do { for try await _ in qBackend.decide(request: req, abortToken: .never) {}; XCTFail("Expected quota") }
        catch let err as ProviderError { XCTAssertEqual(err, .quotaOrRateLimited(retryAfterSeconds: nil)) }
        let turnsBeforeTempFail = qTurns.withLock { $0 }
        let launchesBeforeRecovery = qLauncher.launchedProcesses.count
        XCTAssertEqual(turnsBeforeTempFail, 2)
        isValid.withLock { $0 = false }
        let tempUnavail = await qBackend.probeReadiness()
        XCTAssertEqual(tempUnavail, .unavailable(.runtimeMissingOrInvalid))
        isValid.withLock { $0 = true }
        let recovered = await qBackend.probeReadiness()
        XCTAssertEqual(recovered, .quotaOrRateLimited(retryAfterSeconds: nil))
        XCTAssertEqual(qTurns.withLock { $0 }, turnsBeforeTempFail)
        XCTAssertEqual(qLauncher.launchedProcesses.count, launchesBeforeRecovery)
        await qBackend.invalidateSession()
    }

    private func waitForPreflightWaiters(_ backend: CodexAppServerBackend, count: Int) async {
        for _ in 0..<2_000 {
            if await backend.preflightWaiterCountForTesting >= count { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for \(count) preflight waiter(s)")
    }

    private func waitForTurnWaiters(_ backend: CodexAppServerBackend, count: Int) async {
        for _ in 0..<2_000 {
            if await backend.turnWaiterCountForTesting >= count { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for \(count) turn waiter(s)")
    }

    func testRound6_B6_ConcurrentHandshakesBothTerminatedOnInvalidate() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }

        let initStarted = expectation(description: "serialized codex handshake started")
        let initCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let launcher = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess(fakePID: 6001) { line, _ in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let method = obj["method"] as? String else { return }
                if method == "initialize" {
                    let count = initCalls.withLock { v -> Int in v += 1; return v }
                    if count == 1 { initStarted.fulfill() }
                }
            }
        }
        let backend = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: launcher, directories: dirs)
        let probe1 = Task { await backend.probeReadiness() }
        let probe2 = Task { await backend.probeReadiness() }
        await fulfillment(of: [initStarted], timeout: 3.0)
        await waitForPreflightWaiters(backend, count: 1)
        await backend.invalidateSession()
        let r1 = await probe1.value
        let r2 = await probe2.value
        XCTAssertEqual(r1, .authRequired)
        XCTAssertEqual(r2, .authRequired)
        XCTAssertEqual(launcher.launchedProcesses.count, 1)
        XCTAssertEqual(initCalls.withLock { $0 }, 1)
        XCTAssertTrue(launcher.launchedProcesses.allSatisfy(\.wasTerminated))
    }

    func testRound7_B6_SerializedPreflightReuseAndWaiterCancel() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))

        // Case B: Concurrent probes during account/read serialize and reuse one subprocess, one account/read, and one bait turn.
        let acctEntered = expectation(description: "account/read entered")
        let acctCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let baitCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let pendingAcct = OSAllocatedUnfairLock<(id: Int, proc: ScriptedCodexSubprocess)?>(initialState: nil)
        let launcherB = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess(fakePID: 6101) { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "initialize" || method == "mcpServerStatus/list" || method == "config/read" {
                    _ = Self.handleHandshake(method: method, id: id, proc: proc); return
                }
                if method == "account/read" {
                    acctCount.withLock { $0 += 1 }
                    pendingAcct.withLock { $0 = (id, proc) }
                    acctEntered.fulfill()
                    return
                }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-r7\"}}}"); return }
                if method == "turn/start" {
                    let n = baitCount.withLock { v -> Int in v += 1; return v }
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(n)\",\"status\":\"inProgress\"}}}")
                    let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                    proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r7\",\"turnId\":\"tu-\(n)\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                    proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r7\",\"turn\":{\"id\":\"tu-\(n)\",\"status\":\"completed\"}}}")
                }
            }
        }
        let backendB = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: launcherB, directories: dirs)
        let pB1 = Task { await backendB.probeReadiness() }
        await fulfillment(of: [acctEntered], timeout: 3.0)
        let pB2 = Task { await backendB.probeReadiness() }
        await waitForPreflightWaiters(backendB, count: 1)
        if let acct = pendingAcct.withLock({ $0 }) {
            acct.proc.emit("{\"id\":\(acct.id),\"result\":{\"account\":{\"type\":\"chatgpt\",\"email\":\"a@example.com\"}}}")
        }
        let rB1 = await pB1.value
        let rB2 = await pB2.value
        XCTAssertEqual(rB1, .ready)
        XCTAssertEqual(rB2, .ready)
        XCTAssertEqual(launcherB.launchedProcesses.count, 1)
        XCTAssertEqual(acctCount.withLock { $0 }, 1)
        XCTAssertEqual(baitCount.withLock { $0 }, 1)
        await backendB.invalidateSession()

        // Case C: Cancelling a queued decide() waiter does not deadlock or disrupt the owning probeReadiness().
        let initEnteredC = expectation(description: "case C init entered")
        let pendingInitC = OSAllocatedUnfairLock<(id: Int, proc: ScriptedCodexSubprocess)?>(initialState: nil)
        let launcherC = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess(fakePID: 6201) { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if method == "initialize" {
                    pendingInitC.withLock { $0 = (id, proc) }
                    initEnteredC.fulfill()
                    return
                }
                if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-r7c\"}}}") }
                if method == "turn/start" {
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-1\",\"status\":\"inProgress\"}}}")
                    let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                    proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r7c\",\"turnId\":\"tu-1\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                    proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r7c\",\"turn\":{\"id\":\"tu-1\",\"status\":\"completed\"}}}")
                }
            }
        }
        let backendC = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: launcherC, directories: dirs)
        let ownerProbe = Task { await backendC.probeReadiness() }
        await fulfillment(of: [initEnteredC], timeout: 3.0)
        let abortSource = AbortEpochSource()
        let waiterAbort = abortSource.issueToken()
        let queuedTask = Task { () -> Error? in
            do { for try await _ in backendC.decide(request: req, abortToken: waiterAbort) {}; return nil }
            catch { return error }
        }
        await waitForPreflightWaiters(backendC, count: 1)
        _ = abortSource.bumpEpoch()
        let queuedErr = await queuedTask.value
        XCTAssertEqual(queuedErr as? ProviderError, .cancelled)
        if let initReq = pendingInitC.withLock({ $0 }) {
            initReq.proc.emit("{\"id\":\(initReq.id),\"result\":{}}")
        }
        let ownerRes = await ownerProbe.value
        XCTAssertEqual(ownerRes, .ready)
        await backendC.invalidateSession()
    }

    func testRound8_B6_B7_B10_PriorWaitGenPreCancelROIAndQueuedQuota() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        let pngReq = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi", roiImagePNG: Data([0x89, 0x50, 0x4E, 0x47])))

        // B6: invalidateSession() while turn2 waits on prior turn1 returns .authRequired without launching turn2.
        let turn1WaitingNextLine = expectation(description: "codex turn1 waiting in nextLine")
        let turn2CancelledTurn1 = expectation(description: "codex turn2 cancelled turn1")
        let turnCountB6 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let nextLineResumeBox = OSAllocatedUnfairLock<CheckedContinuation<String?, Never>?>(initialState: nil)
        let launcherB6 = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess(
                fakePID: 6301,
                onHeldNextLine: {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                            nextLineResumeBox.withLock { $0 = cont }
                            turn1WaitingNextLine.fulfill()
                        }
                    } onCancel: {
                        turn2CancelledTurn1.fulfill()
                    }
                },
                onWrite: { line, proc in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                    if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                    if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-r8b6\"}}}") }
                    if method == "turn/start" {
                        let c = turnCountB6.withLock { v -> Int in v += 1; return v }
                        proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"inProgress\"}}}")
                        if c == 1 {
                            let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                            proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r8b6\",\"turnId\":\"tu-1\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                            proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r8b6\",\"turn\":{\"id\":\"tu-1\",\"status\":\"completed\"}}}")
                        } else if c == 2 {
                            proc.armNextLineHoldAfter(1)
                        }
                    }
                }
            )
        }
        let backendB6 = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: launcherB6, directories: dirs)
        let readyB6 = await backendB6.probeReadiness(); XCTAssertEqual(readyB6, .ready)
        let t1 = Task { for try await _ in backendB6.decide(request: req, abortToken: .never) {} }
        await fulfillment(of: [turn1WaitingNextLine], timeout: 3.0)
        let t2 = Task { () -> Error? in
            do { for try await _ in backendB6.decide(request: req, abortToken: .never) {}; return nil }
            catch { return error }
        }
        await fulfillment(of: [turn2CancelledTurn1], timeout: 3.0)
        await backendB6.invalidateSession()
        nextLineResumeBox.withLock { let c = $0; $0 = nil; return c }?.resume(returning: nil)
        _ = try? await t1.value
        let t2Err = await t2.value
        XCTAssertEqual(t2Err as? ProviderError, .authRequired)
        XCTAssertEqual(turnCountB6.withLock { $0 }, 2)

        // B7: Pre-aborted decide() does not unlink another running turn's ephemeral ROI PNG.
        func countPNGs(under dir: URL) -> Int {
            guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return -1 }
            var total = 0
            for case let url as URL in en where url.pathExtension == "png" { total += 1 }
            return total
        }
        let roiTurnEntered = expectation(description: "roi turn started")
        let roiTurnBox = OSAllocatedUnfairLock<ScriptedCodexSubprocess?>(initialState: nil)
        let roiTurnCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let launcherB7 = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess(fakePID: 6401) { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-r8b7\"}}}") }
                if method == "turn/start" {
                    let c = roiTurnCount.withLock { v -> Int in v += 1; return v }
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"inProgress\"}}}")
                    if c == 1 {
                        let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                        proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r8b7\",\"turnId\":\"tu-1\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r8b7\",\"turn\":{\"id\":\"tu-1\",\"status\":\"completed\"}}}")
                    } else if c == 2 {
                        roiTurnBox.withLock { $0 = proc }
                        roiTurnEntered.fulfill()
                    }
                }
            }
        }
        let backendB7 = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: launcherB7, directories: dirs)
        let readyB7 = await backendB7.probeReadiness(); XCTAssertEqual(readyB7, .ready)
        let roiTask = Task { for try await _ in backendB7.decide(request: pngReq, abortToken: .never) {} }
        await fulfillment(of: [roiTurnEntered], timeout: 3.0)
        XCTAssertEqual(countPNGs(under: dirs.ephemeralROIDir), 1)

        let preAbortSource = AbortEpochSource()
        let preAbortedToken = preAbortSource.issueToken()
        _ = preAbortSource.bumpEpoch()
        let abortedErr: Error?
        do { for try await _ in backendB7.decide(request: req, abortToken: preAbortedToken) {}; abortedErr = nil }
        catch { abortedErr = error }
        XCTAssertEqual(abortedErr as? ProviderError, .cancelled)
        XCTAssertEqual(countPNGs(under: dirs.ephemeralROIDir), 1)

        if let proc = roiTurnBox.withLock({ $0 }) {
            let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"done\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
            proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r8b7\",\"turnId\":\"tu-2\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
            proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r8b7\",\"turn\":{\"id\":\"tu-2\",\"status\":\"completed\"}}}")
        }
        try await roiTask.value
        XCTAssertEqual(countPNGs(under: dirs.ephemeralROIDir), 0)
        await backendB7.invalidateSession()

        // B10: Queued preflight waiter observes indefinite quota recorded by lock owner without issuing a second bait turn.
        let baitEnteredQ = expectation(description: "quota bait entered")
        let baitTurnsQ = OSAllocatedUnfairLock<Int>(initialState: 0)
        let baitProcBox = OSAllocatedUnfairLock<ScriptedCodexSubprocess?>(initialState: nil)
        let launcherQ = ScriptedCodexLauncher { _ in
            ScriptedCodexSubprocess(fakePID: 6501) { line, proc in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-r8q\"}}}") }
                if method == "turn/start" {
                    let c = baitTurnsQ.withLock { v -> Int in v += 1; return v }
                    proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"tu-\(c)\",\"status\":\"inProgress\"}}}")
                    baitProcBox.withLock { $0 = proc }
                    baitEnteredQ.fulfill()
                }
            }
        }
        let backendQ = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: launcherQ, directories: dirs)
        let qp1 = Task { await backendQ.probeReadiness() }
        await fulfillment(of: [baitEnteredQ], timeout: 3.0)
        let qp2 = Task { await backendQ.probeReadiness() }
        await waitForPreflightWaiters(backendQ, count: 1)
        baitProcBox.withLock { $0 }?.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r8q\",\"turn\":{\"id\":\"tu-1\",\"status\":\"failed\",\"error\":{\"codexErrorInfo\":\"rateLimitExceeded\",\"message\":\"Quota\"}}}}")
        let qr1 = await qp1.value
        let qr2 = await qp2.value
        let qr3 = await backendQ.probeReadiness()
        XCTAssertEqual(qr1, .quotaOrRateLimited(retryAfterSeconds: nil))
        XCTAssertEqual(qr2, .quotaOrRateLimited(retryAfterSeconds: nil))
        XCTAssertEqual(qr3, .quotaOrRateLimited(retryAfterSeconds: nil))
        XCTAssertEqual(baitTurnsQ.withLock { $0 }, 1)
        await backendQ.invalidateSession()
    }

    func testRound9_ThreeConcurrentTurnsSerializeStrictly() async throws {
        let (root, dirs) = try makeDirs()
        defer { try? FileManager.default.removeItem(at: root) }
        func countPNGs(under dir: URL) -> Int {
            guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return -1 }
            var total = 0
            for case let url as URL in en where url.pathExtension == "png" { total += 1 }
            return total
        }
        let pngReq = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi", roiImagePNG: Data([0x89, 0x50, 0x4E, 0x47])))
        let t1Entered = expectation(description: "codex t1 held in nextLine")
        struct TurnState {
            var turnSeq = 0
            var userCount = 0
            var inFlight = 0
            var maxConcurrent = 0
            var loserExited = false
            var t1Cancelled = false
            var t1Resumed = false
            var t1Cont: CheckedContinuation<String?, Never>?
            var t2HoldCancelled = false
            var t2HoldResumed = false
            var t2HoldCont: CheckedContinuation<String?, Never>?
            var t1TurnID = ""
            var t2HoldTurnID = ""
            var heldProc: ScriptedCodexSubprocess?
        }
        let state = OSAllocatedUnfairLock<TurnState>(initialState: TurnState())
        let doneJSON = "{\"mode\":\"done\",\"replyText\":\"ok\",\"annotations\":null,\"action\":null}"
        let escapedDone = doneJSON.replacingOccurrences(of: "\"", with: "\\\"")
        let launcher = ScriptedCodexLauncher { _ in
            let activeProcTurnIDs = OSAllocatedUnfairLock<Set<String>>(initialState: [])
            let endTurn: @Sendable (String) -> Void = { tid in
                let removed = activeProcTurnIDs.withLock { $0.remove(tid) != nil }
                if removed { state.withLock { if $0.inFlight > 0 { $0.inFlight -= 1 } } }
            }
            let endAllProcTurns: @Sendable () -> Void = {
                let count = activeProcTurnIDs.withLock { s -> Int in
                    let n = s.count; s.removeAll(); return n
                }
                if count > 0 { state.withLock { $0.inFlight = max(0, $0.inFlight - count) } }
            }
            return ScriptedCodexSubprocess(
                fakePID: 6601,
                onHeldNextLine: {
                    let (isFirst, heldTID) = state.withLock { s -> (Bool, String) in
                        let first = s.userCount == 1
                        return (first, first ? s.t1TurnID : s.t2HoldTurnID)
                    }
                    if isFirst {
                        let out = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                            state.withLock { s in s.t1Cont = cont }
                            t1Entered.fulfill()
                        }
                        endTurn(heldTID)
                        return out
                    } else {
                        let out = await withTaskCancellationHandler {
                            await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                                let (immediate, tid, proc) = state.withLock { s -> (String?, String, ScriptedCodexSubprocess?) in
                                    if s.loserExited {
                                        s.t2HoldResumed = true
                                        return ("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r9\",\"turnId\":\"\(s.t2HoldTurnID)\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(escapedDone)\"}}}", s.t2HoldTurnID, s.heldProc)
                                    }
                                    if s.t2HoldCancelled || s.t2HoldResumed { s.t2HoldResumed = true; return (nil, s.t2HoldTurnID, nil) }
                                    s.t2HoldCont = cont
                                    return ("__HOLD__", s.t2HoldTurnID, nil)
                                }
                                if immediate != "__HOLD__" {
                                    if immediate != nil, let proc {
                                        proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r9\",\"turn\":{\"id\":\"\(tid)\",\"status\":\"completed\"}}}")
                                    }
                                    cont.resume(returning: immediate)
                                }
                            }
                        } onCancel: {
                            let cont = state.withLock { s -> CheckedContinuation<String?, Never>? in
                                s.t2HoldCancelled = true
                                guard !s.t2HoldResumed, let c = s.t2HoldCont else { return nil }
                                s.t2HoldResumed = true; s.t2HoldCont = nil; return c
                            }
                            cont?.resume(returning: nil)
                        }
                        endTurn(heldTID)
                        return out
                    }
                },
                onTerminate: {
                    endAllProcTurns()
                },
                onWrite: { line, proc in
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int, let method = obj["method"] as? String else { return }
                    if Self.handleHandshake(method: method, id: id, proc: proc) { return }
                    if method == "thread/start" { proc.emit("{\"id\":\(id),\"result\":{\"thread\":{\"id\":\"th-r9\"}}}") }
                    if method == "turn/start" {
                        let params = obj["params"] as? [String: Any]
                        let input = (params?["input"] as? [[String: Any]]) ?? []
                        let userText = input.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        let isBait = userText.contains(CLIToolBaitPreflight.prompt)
                        let (tid, shouldCompleteNow) = state.withLock { s -> (String, Bool) in
                            s.turnSeq += 1
                            let turnID = "tu-\(s.turnSeq)"
                            if isBait { return (turnID, true) }
                            s.userCount += 1
                            s.inFlight += 1
                            s.maxConcurrent = max(s.maxConcurrent, s.inFlight)
                            s.heldProc = proc
                            if s.userCount == 1 { s.t1TurnID = turnID }
                            else if s.userCount == 2 { s.t2HoldTurnID = turnID }
                            return (turnID, s.userCount >= 3 || (s.userCount == 2 && s.loserExited))
                        }
                        if !isBait {
                            activeProcTurnIDs.withLock { _ = $0.insert(tid) }
                        }
                        proc.emit("{\"id\":\(id),\"result\":{\"turn\":{\"id\":\"\(tid)\",\"status\":\"inProgress\"}}}")
                        if isBait {
                            let txt = "{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"preflight-ok\\\",\\\"annotations\\\":null,\\\"action\\\":null}"
                            proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r9\",\"turnId\":\"\(tid)\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(txt)\"}}}")
                            proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r9\",\"turn\":{\"id\":\"\(tid)\",\"status\":\"completed\"}}}")
                        } else if shouldCompleteNow {
                            proc.emit("{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r9\",\"turnId\":\"\(tid)\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(escapedDone)\"}}}")
                            proc.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r9\",\"turn\":{\"id\":\"\(tid)\",\"status\":\"completed\"}}}")
                            endTurn(tid)
                        } else {
                            proc.armNextLineHoldAfter(1)
                        }
                    }
                }
            )
        }
        let backend = CodexAppServerBackend(configuration: makeEndpoint(), binaryVerifier: ValidTestBinaryVerifier(), launcher: launcher, directories: dirs)
        let ready = await backend.probeReadiness(); XCTAssertEqual(ready, .ready)

        let t1 = Task { () -> Error? in
            do { for try await _ in backend.decide(request: pngReq, abortToken: .never) {}; return nil }
            catch { return error }
        }
        await fulfillment(of: [t1Entered], timeout: 3.0)
        let t2 = Task { () -> Error? in
            let err: Error?
            do { for try await _ in backend.decide(request: pngReq, abortToken: .never) {}; err = nil }
            catch { err = error }
            let release = state.withLock { s -> (CheckedContinuation<String?, Never>?, ScriptedCodexSubprocess?, String) in
                s.loserExited = true
                guard !s.t2HoldResumed, let c = s.t2HoldCont else { return (nil, nil, s.t2HoldTurnID) }
                s.t2HoldResumed = true; s.t2HoldCont = nil; return (c, s.heldProc, s.t2HoldTurnID)
            }
            if let cont = release.0 {
                release.1?.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r9\",\"turn\":{\"id\":\"\(release.2)\",\"status\":\"completed\"}}}")
                cont.resume(returning: "{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r9\",\"turnId\":\"\(release.2)\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(escapedDone)\"}}}")
            }
            return err
        }
        let t3 = Task { () -> Error? in
            let err: Error?
            do { for try await _ in backend.decide(request: pngReq, abortToken: .never) {}; err = nil }
            catch { err = error }
            let release = state.withLock { s -> (CheckedContinuation<String?, Never>?, ScriptedCodexSubprocess?, String) in
                s.loserExited = true
                guard !s.t2HoldResumed, let c = s.t2HoldCont else { return (nil, nil, s.t2HoldTurnID) }
                s.t2HoldResumed = true; s.t2HoldCont = nil; return (c, s.heldProc, s.t2HoldTurnID)
            }
            if let cont = release.0 {
                release.1?.emit("{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th-r9\",\"turn\":{\"id\":\"\(release.2)\",\"status\":\"completed\"}}}")
                cont.resume(returning: "{\"method\":\"item/completed\",\"params\":{\"threadId\":\"th-r9\",\"turnId\":\"\(release.2)\",\"item\":{\"type\":\"agentMessage\",\"text\":\"\(escapedDone)\"}}}")
            }
            return err
        }
        await waitForTurnWaiters(backend, count: 2)
        let t1Cont = state.withLock { s -> CheckedContinuation<String?, Never>? in
            guard !s.t1Resumed, let c = s.t1Cont else { return nil }
            s.t1Resumed = true; s.t1Cont = nil; return c
        }
        t1Cont?.resume(returning: nil)
        let r1 = await t1.value
        let r2 = await t2.value
        let r3 = await t3.value
        XCTAssertEqual(r1 as? ProviderError, .cancelled)
        let results = [r2, r3]
        XCTAssertEqual(results.filter { $0 == nil }.count, 1, "Exactly one of t2/t3 must succeed, got \(results)")
        XCTAssertEqual(results.filter { ($0 as? ProviderError) == .cancelled }.count, 1, "Exactly one of t2/t3 must be cancelled, got \(results)")
        XCTAssertEqual(state.withLock { $0.maxConcurrent }, 1)
        XCTAssertEqual(state.withLock { $0.inFlight }, 0)
        XCTAssertEqual(countPNGs(under: dirs.ephemeralROIDir), 0)
        await backend.invalidateSession()
    }
}
