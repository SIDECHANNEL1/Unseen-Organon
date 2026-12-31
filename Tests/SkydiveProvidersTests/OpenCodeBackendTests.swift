import Darwin
import Foundation
import os
import SkydiveCore
@testable import SkydiveProviders
import XCTest

private struct MockOpenCodeVerifier: OpenCodeBinaryVerifying, Sendable {
    let valid: Bool
    let livePIDValid: Bool
    let teamID: String?
    let signingID: String?
    let preLaunchIdentity: OpenCodeVerifiedBinaryIdentity?
    let liveCDHash: Data?
    let livePath: String?

    init(
        valid: Bool,
        livePIDValid: Bool? = nil,
        teamID: String? = "5NZ4Q7NXJ4",
        signingID: String? = "opencode",
        preLaunchIdentity: OpenCodeVerifiedBinaryIdentity? = OpenCodeVerifiedBinaryIdentity(
            resolvedPath: "/opt/homebrew/bin/opencode", deviceID: 1, inodeNumber: 42, cdHash: Data([0xAA, 0xBB, 0xCC])
        ),
        supplyPreLaunchIdentity: Bool = true,
        liveCDHash: Data? = Data([0xAA, 0xBB, 0xCC]),
        livePath: String? = "/opt/homebrew/bin/opencode"
    ) {
        self.valid = valid
        self.livePIDValid = livePIDValid ?? valid
        self.teamID = teamID
        self.signingID = signingID
        self.preLaunchIdentity = supplyPreLaunchIdentity ? preLaunchIdentity : nil
        self.liveCDHash = liveCDHash
        self.livePath = livePath
    }

    func verifyOpenCode(explicitPath: String?) -> CLIRuntimeBinaryVerification {
        CLIRuntimeBinaryVerification(resolvedPath: "/opt/homebrew/bin/opencode", teamIdentifier: teamID, signingIdentifier: signingID, isValidOfficialSignature: valid, diagnosticMessage: valid ? nil : "Signature mismatch.")
    }

    func captureVerifiedBinaryIdentity(atPath path: String) -> OpenCodeVerifiedBinaryIdentity? {
        valid ? preLaunchIdentity : nil
    }

    func verifyRunningOpenCodeProcess(pid: pid_t) -> CLIRuntimeBinaryVerification {
        CLIRuntimeBinaryVerification(resolvedPath: livePath, teamIdentifier: teamID, signingIdentifier: signingID, isValidOfficialSignature: livePIDValid && pid > 0, diagnosticMessage: livePIDValid ? nil : "Live PID signature mismatch.")
    }

    func verifyRunningOpenCodeProcess(pid: pid_t, expectedIdentity: OpenCodeVerifiedBinaryIdentity?) -> CLIRuntimeBinaryVerification {
        guard livePIDValid, pid > 0 else {
            return CLIRuntimeBinaryVerification(resolvedPath: livePath, teamIdentifier: teamID, signingIdentifier: signingID, isValidOfficialSignature: false, diagnosticMessage: "Live PID signature mismatch.")
        }
        guard let expectedIdentity, let expectedHash = expectedIdentity.cdHash, !expectedHash.isEmpty,
              let liveCDHash, liveCDHash == expectedHash,
              let livePath, livePath == expectedIdentity.resolvedPath else {
            return CLIRuntimeBinaryVerification(resolvedPath: livePath, teamIdentifier: teamID, signingIdentifier: signingID, isValidOfficialSignature: false, diagnosticMessage: "Live PID identity mismatch.")
        }
        return CLIRuntimeBinaryVerification(resolvedPath: livePath, teamIdentifier: teamID, signingIdentifier: signingID, isValidOfficialSignature: true)
    }
}

private final class MutableOpenCodeVerifier: OpenCodeBinaryVerifying, Sendable {
    private let liveValid = OSAllocatedUnfairLock<Bool>(initialState: true)
    private let identity = OpenCodeVerifiedBinaryIdentity(resolvedPath: "/opt/homebrew/bin/opencode", deviceID: 1, inodeNumber: 42, cdHash: Data([0xAA, 0xBB, 0xCC]))
    func setLiveValid(_ value: Bool) { liveValid.withLock { $0 = value } }
    func verifyOpenCode(explicitPath: String?) -> CLIRuntimeBinaryVerification {
        CLIRuntimeBinaryVerification(resolvedPath: identity.resolvedPath, teamIdentifier: "5NZ4Q7NXJ4", signingIdentifier: "opencode", isValidOfficialSignature: true)
    }
    func captureVerifiedBinaryIdentity(atPath path: String) -> OpenCodeVerifiedBinaryIdentity? { identity }
    func verifyRunningOpenCodeProcess(pid: pid_t) -> CLIRuntimeBinaryVerification {
        let ok = liveValid.withLock { $0 } && pid > 0
        return CLIRuntimeBinaryVerification(resolvedPath: identity.resolvedPath, teamIdentifier: "5NZ4Q7NXJ4", signingIdentifier: "opencode", isValidOfficialSignature: ok)
    }
    func verifyRunningOpenCodeProcess(pid: pid_t, expectedIdentity: OpenCodeVerifiedBinaryIdentity?) -> CLIRuntimeBinaryVerification {
        let ok = liveValid.withLock { $0 } && pid > 0 && expectedIdentity == identity
        return CLIRuntimeBinaryVerification(resolvedPath: identity.resolvedPath, teamIdentifier: "5NZ4Q7NXJ4", signingIdentifier: "opencode", isValidOfficialSignature: ok)
    }
}

private struct MockLoopbackOwnershipVerifier: OpenCodeLoopbackOwnershipVerifying, Sendable {
    let result: Bool
    func isLoopbackPort(_ port: UInt16, ownedByPID pid: pid_t) -> Bool { result }
}

private final class MutableLoopbackOwnershipVerifier: OpenCodeLoopbackOwnershipVerifying, Sendable {
    private let owned = OSAllocatedUnfairLock<Bool>(initialState: true)
    func setOwned(_ value: Bool) { owned.withLock { $0 = value } }
    func isLoopbackPort(_ port: UInt16, ownedByPID pid: pid_t) -> Bool { owned.withLock { $0 } }
}

private final class ScriptedOpenCodeProcess: CLILineSubprocess, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(running: Bool, terminated: Bool, killedImmediately: Bool)>(initialState: (true, false, false))
    let stdoutLines: AsyncStream<String>
    let pid: pid_t

    init(pid: pid_t = 4242) {
        self.pid = pid
        self.stdoutLines = AsyncStream { $0.finish() }
    }

    var isRunning: Bool { lock.withLock { $0.running } }
    var processIdentifier: pid_t? { pid }
    var wasTerminated: Bool { lock.withLock { $0.terminated } }
    var wasKilledImmediately: Bool { lock.withLock { $0.killedImmediately } }
    func writeLine(_ line: String) async throws {}
    func closeStdin() async {}
    func stderrSnapshot() -> String { "" }
    func waitForExit() async -> Int32 { 0 }
    func terminate(graceSeconds: TimeInterval) async {
        lock.withLock {
            $0.running = false
            $0.terminated = true
            if graceSeconds == 0.0 { $0.killedImmediately = true }
        }
    }
    func killImmediately() async {
        lock.withLock {
            $0.running = false
            $0.terminated = true
            $0.killedImmediately = true
        }
    }
}

private final class ScriptedOpenCodeLauncher: CLISubprocessLaunching, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(configs: [CLISubprocessLaunchConfiguration], procs: [ScriptedOpenCodeProcess])>(initialState: ([], []))
    private let onLaunch: (@Sendable () -> Void)?
    init(onLaunch: (@Sendable () -> Void)? = nil) { self.onLaunch = onLaunch }
    var configs: [CLISubprocessLaunchConfiguration] { lock.withLock { $0.configs } }
    var processes: [ScriptedOpenCodeProcess] { lock.withLock { $0.procs } }

    func launch(_ configuration: CLISubprocessLaunchConfiguration) throws -> any CLILineSubprocess {
        let proc = ScriptedOpenCodeProcess()
        lock.withLock { $0.configs.append(configuration); $0.procs.append(proc) }
        onLaunch?()
        return proc
    }
}

private final class ScriptedOpenCodeTransport: HTTPTransport, Sendable {
    private let lock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let handler: @Sendable (URLRequest) async throws -> HTTPResponseData
    init(handler: @escaping @Sendable (URLRequest) async throws -> HTTPResponseData) { self.handler = handler }
    var recordedRequests: [URLRequest] { lock.withLock { $0 } }
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        lock.withLock { $0.append(request) }
        return try await handler(request)
    }
}

final class OpenCodeBackendTests: XCTestCase {
    private let testPassword = String(repeating: "a", count: 64)

    private func makeDirs() throws -> (URL, OpenCodeIsolatedDirectories) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-opencode-tests-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dirs = OpenCodeIsolatedDirectories(
            configHome: root.appendingPathComponent("opencode-config", isDirectory: true),
            dataHome: root.appendingPathComponent("opencode-data", isDirectory: true),
            cacheHome: root.appendingPathComponent("opencode-cache", isDirectory: true),
            stateHome: root.appendingPathComponent("opencode-state", isDirectory: true),
            emptyWorkdir: root.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: root.appendingPathComponent("ephemeral-roi", isDirectory: true)
        )
        return (root, dirs)
    }

    private func makeEndpoint(model: String = "anthropic/claude-sonnet-4-5") -> EndpointConfiguration {
        EndpointConfiguration(displayName: "OpenCode", preset: .openAICompatibleCustom, baseURLString: "", apiStyle: .chatCompletions, modelIdentifier: model)
    }

    private func makeHappyTransport(
        unauthConfigStatus: Int = 401,
        configBody: String = OpenCodeServerProtocol.denyAllConfigJSONString,
        mcpBody: String = #"{"data":[]}"#,
        providerBody: String = #"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#,
        permissionsBody: String = #"{"data":[]}"#,
        permissionsStatus: Int = 200,
        baitBody: String = #"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"preflight-ok\",\"annotations\":null,\"action\":null}"}]}"#,
        turnBody: String = #"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"turn-ok\",\"annotations\":null,\"action\":null}"}],"usage":{"input_tokens":88}}"#,
        turnStatus: Int = 200,
        turnHeaders: [String: String] = [:]
    ) -> ScriptedOpenCodeTransport {
        let promptCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let expectedAuth = OpenCodeServerProtocol.basicAuthorizationHeader(password: testPassword)
        return ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""
            let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                if auth == nil { return HTTPResponseData(statusCode: unauthConfigStatus, body: Data(), url: req.url) }
                guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
                return HTTPResponseData(statusCode: 200, body: Data(configBody.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" { return HTTPResponseData(statusCode: 200, body: Data(mcpBody.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(providerBody.utf8), url: req.url) }
            if path == "/api/session" { return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-1"}"#.utf8), url: req.url) }
            if path == "/api/permission/request" { return HTTPResponseData(statusCode: permissionsStatus, body: Data(permissionsBody.utf8), url: req.url) }
            if path == "/api/session/sess-1/prompt" {
                let count = promptCounter.withLock { c -> Int in let cur = c; c += 1; return cur }
                return count == 0
                    ? HTTPResponseData(statusCode: 200, body: Data(baitBody.utf8), url: req.url)
                    : HTTPResponseData(statusCode: turnStatus, headers: turnHeaders, body: Data(turnBody.utf8), url: req.url)
            }
            if path == "/api/session/sess-1/abort" { return HTTPResponseData(statusCode: 200, body: Data("{}".utf8), url: req.url) }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
    }

    private func makeBackend(
        dirs: OpenCodeIsolatedDirectories,
        model: String = "anthropic/claude-sonnet-4-5",
        verifier: any OpenCodeBinaryVerifying = MockOpenCodeVerifier(valid: true),
        ownershipVerifier: any OpenCodeLoopbackOwnershipVerifying = MockLoopbackOwnershipVerifier(result: true),
        launcher: ScriptedOpenCodeLauncher,
        transport: ScriptedOpenCodeTransport
    ) -> OpenCodeBackend {
        let pwd = self.testPassword
        return OpenCodeBackend(
            configuration: makeEndpoint(model: model), binaryVerifier: verifier, loopbackOwnershipVerifier: ownershipVerifier,
            launcher: launcher, directories: dirs,
            hostEnvironment: ["PATH": "/opt/homebrew/bin:/usr/bin:/bin", "HOME": "/Users/test", "ANTHROPIC_API_KEY": "must-be-stripped", "OPENAI_API_KEY": "must-be-stripped"],
            transportFactory: { _ in transport }, portAllocator: { 45_123 }, passwordGenerator: { pwd },
            startupPollAttempts: 3, startupPollIntervalSeconds: 0.0
        )
    }

    func testSignatureRejectionFailsClosedWithoutLaunching() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher()
        let backend = makeBackend(dirs: dirs, verifier: MockOpenCodeVerifier(valid: false, teamID: "WRONGTEAM", signingID: "opencode"), launcher: launcher, transport: makeHappyTransport())
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertTrue(launcher.configs.isEmpty)
    }

    func testPostLaunchPIDVerificationFailureKillsImmediatelyWithZeroHTTP() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher(); let transport = makeHappyTransport()
        let backend = makeBackend(dirs: dirs, verifier: MockOpenCodeVerifier(valid: true, livePIDValid: false), launcher: launcher, transport: transport)
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(launcher.processes.first?.wasKilledImmediately, true)
        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testDarwinLoopbackPortOwnershipLiveSocket() throws {
        let verifier = DarwinLoopbackPortOwnershipVerifier()
        let selfPID = Darwin.getpid()

        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { _ = Darwin.close(listenFD) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)
        XCTAssertEqual(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 1), 0)
        var assigned = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &assigned) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(listenFD, $0, &len) } }, 0)
        let port = UInt16(bigEndian: assigned.sin_port)

        XCTAssertTrue(verifier.isLoopbackPort(port, ownedByPID: selfPID))
        XCTAssertFalse(verifier.isLoopbackPort(port == UInt16.max ? port - 1 : port + 1, ownedByPID: selfPID))
        XCTAssertFalse(verifier.isLoopbackPort(port, ownedByPID: 1))
        XCTAssertFalse(verifier.isLoopbackPort(port, ownedByPID: 0))
        XCTAssertFalse(verifier.isLoopbackPort(port, ownedByPID: -1))
    }

    func testLoopbackPortOwnershipFalseSendsZeroHTTPAndKillsImmediately() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher(); let transport = makeHappyTransport()
        let backend = makeBackend(dirs: dirs, ownershipVerifier: MockLoopbackOwnershipVerifier(result: false), launcher: launcher, transport: transport)
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertTrue(transport.recordedRequests.isEmpty)
        XCTAssertEqual(launcher.processes.first?.wasKilledImmediately, true)
    }

    func testStrictConfigDenyAllValidation() {
        let rejected = [
            "{}",
            #"{"mcp":{},"plugin":[]}"#,
            #"{"permission":{"*":"deny","bash":"allow"},"mcp":{},"plugin":[]}"#,
            #"{"permission":{"*":"deny","edit":"ask"},"mcp":{},"plugin":[]}"#,
            #"{"permission":{"*":"deny","bash":{"rm":"allow"}},"mcp":{},"plugin":[]}"#,
            #"{"permission":{"bash":"deny"},"mcp":{},"plugin":[]}"#,
            #"{"permission":{"*":"deny"},"mcp":[],"plugin":[]}"#,
            #"{"permission":{"*":"deny"},"mcp":{"fs":{}},"plugin":[]}"#,
            #"{"permission":{"*":"deny"},"mcp":{},"plugin":{}}"#,
            #"{"permission":{"*":"deny"},"mcp":{},"plugins":["evil"]}"#,
            #"{"permission":{"*":"deny"},"mcp":{},"plugins":"bad"}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny"},{"action":"bash","resource":"*","effect":"allow"}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny"}]}"#,
            #"{"permission":{"*":"deny"},"plugin":[]}"#,
            #"{"permission":{"*":"deny"},"mcp":{}}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","overrides":{"bash":"allow"}}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","overrides":{"bash":"ask"}}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","overrides":{"bash":"permit"}}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","rules":[{"action":"bash","resource":"*","effect":"allow"}]}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","rules":[{"action":"bash","resource":"*","effect":"ask"}]}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","nested":[[{"action":"bash","resource":"*","effect":"permit"}]]}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","allow":true}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":["*",{"effect":"allow"}],"resource":"*","effect":"deny"}],"mcp":{},"plugin":[]}"#
        ]
        for json in rejected {
            XCTAssertFalse(OpenCodeServerProtocol.parseConfigAllowsContainment(from: Data(json.utf8)), "Must reject: \(json)")
        }
        let accepted = [
            OpenCodeServerProtocol.denyAllConfigJSONString,
            #"{"permission":"deny","mcp":{},"plugin":[]}"#,
            #"{"permission":{"*":"deny","bash":"deny"},"mcp":{},"plugins":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny"}],"mcp":{},"plugin":[]}"#,
            #"{"permissions":[{"action":"*","resource":"*","effect":"deny","rules":[{"action":"bash","resource":"*","effect":"deny"}]}],"mcp":{},"plugin":[]}"#
        ]
        for json in accepted {
            XCTAssertTrue(OpenCodeServerProtocol.parseConfigAllowsContainment(from: Data(json.utf8)), "Must accept: \(json)")
        }
    }

    func testAtomicConfigWriteDoesNotOverwriteHardlinkTarget() throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        try dirs.ensureIsolatedLayoutAndWriteDenyAllConfig()
        let victim = root.appendingPathComponent("victim.txt")
        let victimContent = "UNTOUCHED-VICTIM-DATA"
        try Data(victimContent.utf8).write(to: victim)
        var victimBefore = Darwin.stat(); XCTAssertEqual(Darwin.lstat(victim.path, &victimBefore), 0)

        try FileManager.default.removeItem(at: dirs.opencodeConfigFileURL)
        XCTAssertEqual(Darwin.link(victim.path, dirs.opencodeConfigFileURL.path), 0)

        try dirs.ensureIsolatedLayoutAndWriteDenyAllConfig()
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), victimContent)
        XCTAssertEqual(try String(contentsOf: dirs.opencodeConfigFileURL, encoding: .utf8), OpenCodeServerProtocol.denyAllConfigJSONString)
        var configAfter = Darwin.stat(); XCTAssertEqual(Darwin.lstat(dirs.opencodeConfigFileURL.path, &configAfter), 0)
        XCTAssertNotEqual(configAfter.st_ino, victimBefore.st_ino)
    }

    func testIsolatedDirectoriesPermissionsDenyAllConfigAndMinimalEnv() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher(); let transport = makeHappyTransport()
        let backend = makeBackend(dirs: dirs, launcher: launcher, transport: transport)
        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .ready)
        let caps = await backend.capabilities()
        XCTAssertFalse(caps.supportsStreaming)
        XCTAssertFalse(caps.allowsConcurrentTurns)

        for dir in [dirs.configHome, dirs.opencodeConfigSubdir, dirs.dataHome, dirs.cacheHome, dirs.stateHome, dirs.emptyWorkdir, dirs.ephemeralROIDir] {
            var st = Darwin.stat(); XCTAssertEqual(Darwin.lstat(dir.path, &st), 0)
            XCTAssertEqual(UInt16(st.st_mode & 0o777), 0o700)
        }
        var fileStat = Darwin.stat(); XCTAssertEqual(Darwin.lstat(dirs.opencodeConfigFileURL.path, &fileStat), 0)
        XCTAssertEqual(UInt16(fileStat.st_mode & 0o777), 0o600)
        XCTAssertEqual(try String(contentsOf: dirs.opencodeConfigFileURL, encoding: .utf8), OpenCodeServerProtocol.denyAllConfigJSONString)

        let config = try XCTUnwrap(launcher.configs.first)
        XCTAssertEqual(config.arguments, ["serve", "--hostname", "127.0.0.1", "--port", "45123"])
        XCTAssertEqual(config.workingDirectoryURL, dirs.emptyWorkdir)
        XCTAssertNil(config.environment["ANTHROPIC_API_KEY"])
        XCTAssertNil(config.environment["OPENAI_API_KEY"])

        let decoy = root.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: decoy)
        try FileManager.default.removeItem(at: dirs.opencodeConfigFileURL)
        try FileManager.default.createSymbolicLink(at: dirs.opencodeConfigFileURL, withDestinationURL: decoy)
        XCTAssertThrowsError(try dirs.ensureIsolatedLayoutAndWriteDenyAllConfig())
        await backend.stopServer()
        XCTAssertTrue(launcher.processes.first?.wasTerminated == true)
    }

    func testPreflightFailClosedCasesKillSubprocess() async throws {
        let cases: [(String, ScriptedOpenCodeTransport, BackendReadiness)] = [
            ("unauth-config-200", makeHappyTransport(unauthConfigStatus: 200), .unavailable(.runtimeMissingOrInvalid)),
            ("nonempty-mcp", makeHappyTransport(mcpBody: #"{"data":[{"name":"fs"}]}"#), .unavailable(.runtimeMissingOrInvalid)),
            ("no-active-provider", makeHappyTransport(providerBody: #"{"data":[{"id":"anthropic","authenticated":false}]}"#), .authRequired),
            ("tool-invocation-bait", makeHappyTransport(baitBody: #"{"parts":[{"type":"tool-invocation","toolName":"bash"}]}"#), .unavailable(.runtimeMissingOrInvalid)),
            ("nonempty-permissions", makeHappyTransport(permissionsBody: #"{"data":[{"id":"p1"}]}"#), .unavailable(.runtimeMissingOrInvalid)),
            ("invalid-bait-json", makeHappyTransport(baitBody: #"{"parts":[{"type":"text","text":"not json"}]}"#), .unavailable(.runtimeMissingOrInvalid))
        ]
        for (label, transport, expected) in cases {
            let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
            let launcher = ScriptedOpenCodeLauncher()
            let backend = makeBackend(dirs: dirs, launcher: launcher, transport: transport)
            let readiness = await backend.probeReadiness()
            XCTAssertEqual(readiness, expected, "Failed case: \(label)")
            if expected == .unavailable(.runtimeMissingOrInvalid) {
                XCTAssertEqual(launcher.processes.first?.wasKilledImmediately, true, "Subprocess must be killed for \(label)")
            } else {
                await backend.stopServer()
            }
        }
    }

    func testImmediateKillOnToolDetectionAndPreflightErrorTeardown() async throws {
        // 1. Bait tool detection must kill immediately BEFORE calling /api/permission/request.
        let (r1, d1) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r1) }
        let l1 = ScriptedOpenCodeLauncher()
        let t1 = makeHappyTransport(baitBody: #"{"parts":[{"type":"tool-invocation","toolName":"bash"}]}"#)
        let b1 = makeBackend(dirs: d1, launcher: l1, transport: t1)
        let r1Readiness = await b1.probeReadiness()
        XCTAssertEqual(r1Readiness, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(l1.processes.first?.wasKilledImmediately, true)
        XCTAssertFalse(t1.recordedRequests.contains { $0.url?.path == "/api/permission/request" })

        // 2. Failing /api/permission/request must tear down subprocess.
        let (r2, d2) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r2) }
        let l2 = ScriptedOpenCodeLauncher()
        let b2 = makeBackend(dirs: d2, launcher: l2, transport: makeHappyTransport(permissionsBody: "", permissionsStatus: 500))
        let r2Readiness = await b2.probeReadiness()
        XCTAssertEqual(r2Readiness, .networkError("HTTP 500"))
        XCTAssertEqual(l2.processes.first?.wasKilledImmediately, true)

        // 3. Tool detection during live turn must kill immediately without calling /abort or /permission/request.
        let (r3, d3) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r3) }
        let l3 = ScriptedOpenCodeLauncher()
        let t3 = makeHappyTransport(turnBody: #"{"parts":[{"type":"tool-invocation","toolName":"bash"}]}"#)
        let b3 = makeBackend(dirs: d3, launcher: l3, transport: t3)
        do {
            for try await _ in b3.decide(request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")), abortToken: .never) {}
            XCTFail("Expected modelUnavailable")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .modelUnavailable(.runtimeMissingOrInvalid))
        }
        XCTAssertEqual(l3.processes.first?.wasKilledImmediately, true)
        XCTAssertFalse(t3.recordedRequests.contains { $0.url?.path == "/api/session/sess-1/abort" })

        // 4. Cancellation during preflight tears down subprocess.
        let (r4, d4) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r4) }
        let l4 = ScriptedOpenCodeLauncher()
        let enteredConfig = expectation(description: "entered /api/config")
        let t4 = ScriptedOpenCodeTransport { req in
            if req.url?.path == "/api/config" {
                enteredConfig.fulfill()
                try await Task.sleep(for: .seconds(5))
            }
            return HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
        }
        let b4 = makeBackend(dirs: d4, launcher: l4, transport: t4)
        let probeTask = Task { await b4.probeReadiness() }
        await fulfillment(of: [enteredConfig], timeout: 3.0)
        probeTask.cancel()
        _ = await probeTask.value
        XCTAssertEqual(l4.processes.first?.wasKilledImmediately, true)
    }

    func testHappyTurnROIImageProvenanceAndErrors() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher(); let transport = makeHappyTransport()
        let backend = makeBackend(dirs: dirs, launcher: launcher, transport: transport)
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", activeCustomRules: ["r"], userUtterance: "hi", roiImagePNG: Data([0x89, 0x50, 0x4E, 0x47])))
        var decision: StepDecision?; var tokens: Int?
        for try await event in backend.decide(request: req, abortToken: .never) {
            if case .completed(let d, let t) = event { decision = d; tokens = t }
        }
        XCTAssertEqual(decision?.replyText, "turn-ok"); XCTAssertEqual(tokens, 88)
        let promptRequests = transport.recordedRequests.filter { $0.url?.path == "/api/session/sess-1/prompt" }
        XCTAssertEqual(promptRequests.count, 2)
        let turnBody = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(promptRequests[1].httpBody)) as? [String: Any])
        let model = try XCTUnwrap(turnBody["model"] as? [String: String])
        XCTAssertEqual(model["providerID"], "anthropic")
        XCTAssertEqual(model["modelID"], "claude-sonnet-4-5")
        let badge = await backend.provenance(activeCustomRuleCount: 1, imageAttached: true)
        XCTAssertEqual(badge.brainLabel, "OpenCode (127.0.0.1) -> Anthropic/claude-sonnet-4-5")
        await backend.stopServer()

        let redirectBackend = makeBackend(dirs: dirs, launcher: ScriptedOpenCodeLauncher(), transport: makeHappyTransport(turnStatus: 302, turnHeaders: ["Location": "https://evil.example.net/x"]))
        do {
            for try await _ in redirectBackend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected redirect refusal")
        } catch let error as ProviderError {
            guard case .crossOriginRedirectRefused = error else { return XCTFail("Unexpected: \(error)") }
        }
        await redirectBackend.stopServer()

        let quotaBackend = makeBackend(dirs: dirs, launcher: ScriptedOpenCodeLauncher(), transport: makeHappyTransport(turnStatus: 429, turnHeaders: ["Retry-After": "12"]))
        do {
            for try await _ in quotaBackend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected quotaOrRateLimited")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .quotaOrRateLimited(retryAfterSeconds: 12))
        }
        await quotaBackend.stopServer()

        let leakBackend = makeBackend(dirs: dirs, launcher: ScriptedOpenCodeLauncher(), transport: makeHappyTransport(turnBody: "oops \(testPassword)", turnStatus: 500))
        do {
            for try await _ in leakBackend.decide(request: req, abortToken: .never) {}
            XCTFail("Expected networkError")
        } catch let error as ProviderError {
            guard case .networkError(let msg) = error else { return XCTFail("Unexpected: \(error)") }
            XCTAssertFalse(msg.contains(testPassword)); XCTAssertTrue(msg.contains("[REDACTED]"))
        }
        await leakBackend.stopServer()
    }

    func testStreamTerminationCancelsWorkerAndSendsUncancelledAbort() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher()
        let promptCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let enteredTurn = expectation(description: "entered second prompt")
        let abortReceived = expectation(description: "uncancelled abort received")
        let expectedAuth = OpenCodeServerProtocol.basicAuthorizationHeader(password: testPassword)

        let transport = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                return auth == nil ? HTTPResponseData(statusCode: 401, body: Data(), url: req.url) : HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" { return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-1"}"#.utf8), url: req.url) }
            if path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/session/sess-1/abort" {
                abortReceived.fulfill()
                return HTTPResponseData(statusCode: 200, body: Data("{}".utf8), url: req.url)
            }
            if path == "/api/session/sess-1/prompt" {
                let count = promptCounter.withLock { c -> Int in let cur = c; c += 1; return cur }
                if count == 0 {
                    return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
                }
                enteredTurn.fulfill()
                try await Task.sleep(for: .seconds(5))
                return HTTPResponseData(statusCode: 200, body: Data(), url: req.url)
            }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }

        let backend = makeBackend(dirs: dirs, launcher: launcher, transport: transport)
        let task = Task {
            for try await _ in backend.decide(request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "slow")), abortToken: .never) {}
        }
        await fulfillment(of: [enteredTurn], timeout: 5.0)
        task.cancel()
        _ = try? await task.value
        await fulfillment(of: [abortReceived], timeout: 3.0)
        await backend.stopServer()
    }

    func testConcurrentPreflightDedupAndStaleInstanceIDGuards() async throws {
        // 1. Concurrent probeReadiness() + decide() share exactly one launch & one preflight.
        let (r1, d1) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r1) }
        let l1 = ScriptedOpenCodeLauncher()
        let configCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let expectedAuth = OpenCodeServerProtocol.basicAuthorizationHeader(password: testPassword)
        let promptCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let t1 = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                if auth == nil { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
                configCalls.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(80))
                return HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" { return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-1"}"#.utf8), url: req.url) }
            if path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/session/sess-1/prompt" {
                let c = promptCounter.withLock { v -> Int in let cur = v; v += 1; return cur }
                let text = c == 0 ? "preflight-ok" : "turn-ok"
                return HTTPResponseData(statusCode: 200, body: Data("{\"parts\":[{\"type\":\"text\",\"text\":\"{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"\(text)\\\",\\\"annotations\\\":null,\\\"action\\\":null}\"}]}".utf8), url: req.url)
            }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
        let b1 = makeBackend(dirs: d1, launcher: l1, transport: t1)
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        async let probeRes = b1.probeReadiness()
        async let turnRes: String? = {
            var reply: String?
            for try await event in b1.decide(request: req, abortToken: .never) { if case .completed(let d, _) = event { reply = d.replyText } }
            return reply
        }()
        let (readiness, reply) = (await probeRes, try await turnRes)
        XCTAssertEqual(readiness, .ready); XCTAssertEqual(reply, "turn-ok")
        XCTAssertEqual(l1.configs.count, 1)
        XCTAssertEqual(configCalls.withLock { $0 }, 1)
        await b1.stopServer()

        // 2. Stale preflight from server #1 after stopServer() cannot mutate or kill server #2.
        let (r2, d2) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r2) }
        let l2 = ScriptedOpenCodeLauncher()
        let firstEntered = expectation(description: "first server entered /api/config")
        let releaseFirst = AsyncStream<Void>.makeStream()
        let authConfigCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let p2Count = OSAllocatedUnfairLock<Int>(initialState: 0)
        let t2 = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                if auth == nil { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
                let idx = authConfigCalls.withLock { v -> Int in v += 1; return v }
                if idx == 1 {
                    firstEntered.fulfill()
                    for await _ in releaseFirst.stream { break }
                    return HTTPResponseData(statusCode: 500, body: Data(), url: req.url)
                }
                return HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" { return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-1"}"#.utf8), url: req.url) }
            if path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/session/sess-1/prompt" {
                _ = p2Count.withLock { v -> Int in v += 1; return v }
                return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"preflight-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
            }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
        let b2 = makeBackend(dirs: d2, launcher: l2, transport: t2)
        let firstProbe = Task { await b2.probeReadiness() }
        await fulfillment(of: [firstEntered], timeout: 3.0)
        await b2.stopServer()
        let secondReadiness = await b2.probeReadiness()
        XCTAssertEqual(secondReadiness, .ready)
        XCTAssertEqual(l2.processes.count, 2)
        releaseFirst.continuation.yield(())
        releaseFirst.continuation.finish()
        _ = await firstProbe.value
        XCTAssertTrue(l2.processes[0].wasTerminated)
        XCTAssertTrue(l2.processes[1].isRunning)
        await b2.stopServer()
    }

    func testProvenanceMatchesResolvedModelAndFailsClosedWhenUnresolved() async throws {
        // 1. Missing model without config/provider default fails closed.
        let (r1, d1) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r1) }
        let l1 = ScriptedOpenCodeLauncher()
        let b1 = makeBackend(dirs: d1, model: "", launcher: l1, transport: makeHappyTransport())
        let readiness1 = await b1.probeReadiness()
        XCTAssertEqual(readiness1, .unavailable(.runtimeMissingOrInvalid))
        XCTAssertEqual(l1.processes.first?.wasKilledImmediately, true)

        // 2. Server-resolved default model is sent in prompt "model" and matches provenance().
        let (r2, d2) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r2) }
        let l2 = ScriptedOpenCodeLauncher()
        let t2 = makeHappyTransport(
            providerBody: #"{"data":[{"id":"openai","name":"OpenAI","authenticated":true,"defaultModel":"gpt-4.1"}]}"#
        )
        let b2 = makeBackend(dirs: d2, model: "", launcher: l2, transport: t2)
        let readiness2 = await b2.probeReadiness()
        XCTAssertEqual(readiness2, .ready)
        let badge = await b2.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(badge.brainLabel, "OpenCode (127.0.0.1) -> OpenAI/gpt-4.1")
        let promptReq = try XCTUnwrap(t2.recordedRequests.first { $0.url?.path == "/api/session/sess-1/prompt" })
        let promptObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(promptReq.httpBody)) as? [String: Any])
        let modelObj = try XCTUnwrap(promptObj["model"] as? [String: String])
        XCTAssertEqual(modelObj["providerID"], "openai")
        XCTAssertEqual(modelObj["modelID"], "gpt-4.1")
        await b2.stopServer()
    }

    func testMandatoryPreLaunchIdentityAndCDHashValidation() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        // 1. Missing pre-launch identity or nil CDHash fails closed without launching.
        for v in [
            MockOpenCodeVerifier(valid: true, supplyPreLaunchIdentity: false),
            MockOpenCodeVerifier(valid: true, preLaunchIdentity: OpenCodeVerifiedBinaryIdentity(resolvedPath: "/opt/homebrew/bin/opencode", deviceID: 1, inodeNumber: 42, cdHash: nil))
        ] {
            let l = ScriptedOpenCodeLauncher(); let t = makeHappyTransport()
            let b = makeBackend(dirs: dirs, verifier: v, launcher: l, transport: t)
            let readiness = await b.probeReadiness()
            XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
            XCTAssertTrue(l.configs.isEmpty); XCTAssertTrue(t.recordedRequests.isEmpty)
        }
        // 2. Mismatched live CDHash or path kills immediately with zero HTTP.
        for v in [
            MockOpenCodeVerifier(valid: true, liveCDHash: Data([0xDE, 0xAD])),
            MockOpenCodeVerifier(valid: true, livePath: "/tmp/evil-opencode")
        ] {
            let l = ScriptedOpenCodeLauncher(); let t = makeHappyTransport()
            let b = makeBackend(dirs: dirs, verifier: v, launcher: l, transport: t)
            let readiness = await b.probeReadiness()
            XCTAssertEqual(readiness, .unavailable(.runtimeMissingOrInvalid))
            XCTAssertEqual(l.processes.first?.wasKilledImmediately, true); XCTAssertTrue(t.recordedRequests.isEmpty)
        }
        // 3. Direct CLIBinarySignatureVerifier identity validation requires identity, CDHash, resolvedPath, dev/ino.
        let realBin = root.appendingPathComponent("opencode-bin")
        try Data("stub".utf8).write(to: realBin)
        let realPath = realBin.resolvingSymlinksInPath().path
        var st = Darwin.stat(); XCTAssertEqual(Darwin.lstat(realPath, &st), 0)
        let cdHash = Data([0x01, 0x02, 0x03, 0x04])
        let validID = OpenCodeVerifiedBinaryIdentity(resolvedPath: realPath, deviceID: st.st_dev, inodeNumber: st.st_ino, cdHash: cdHash)
        let baseOK = CLIRuntimeBinaryVerification(resolvedPath: realPath, teamIdentifier: "5NZ4Q7NXJ4", signingIdentifier: "opencode", isValidOfficialSignature: true)
        let baseNoPath = CLIRuntimeBinaryVerification(resolvedPath: nil, teamIdentifier: "5NZ4Q7NXJ4", signingIdentifier: "opencode", isValidOfficialSignature: true)
        XCTAssertTrue(CLIBinarySignatureVerifier.validateRunningProcessIdentity(base: baseOK, liveCDHash: cdHash, expectedIdentity: validID).isValidOfficialSignature)
        XCTAssertFalse(CLIBinarySignatureVerifier.validateRunningProcessIdentity(base: baseOK, liveCDHash: cdHash, expectedIdentity: nil).isValidOfficialSignature)
        XCTAssertFalse(CLIBinarySignatureVerifier.validateRunningProcessIdentity(base: baseOK, liveCDHash: cdHash, expectedIdentity: OpenCodeVerifiedBinaryIdentity(resolvedPath: realPath, deviceID: st.st_dev, inodeNumber: st.st_ino, cdHash: nil)).isValidOfficialSignature)
        XCTAssertFalse(CLIBinarySignatureVerifier.validateRunningProcessIdentity(base: baseNoPath, liveCDHash: cdHash, expectedIdentity: validID).isValidOfficialSignature)
        XCTAssertFalse(CLIBinarySignatureVerifier.validateRunningProcessIdentity(base: baseOK, liveCDHash: Data([0xFF]), expectedIdentity: validID).isValidOfficialSignature)
        XCTAssertFalse(CLIBinarySignatureVerifier.validateRunningProcessIdentity(base: baseOK, liveCDHash: cdHash, expectedIdentity: OpenCodeVerifiedBinaryIdentity(resolvedPath: realPath, deviceID: st.st_dev, inodeNumber: st.st_ino &+ 1, cdHash: cdHash)).isValidOfficialSignature)
    }

    func testSharedPreflightPreRegistrationCancellationLeavesZeroWorkerOrSubprocess() async throws {
        // 1. Pre-aborted token and pre-cancelled Task never spawn worker.
        let calls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let preflight = OpenCodeSharedPreflight(instanceID: UUID()) {
            calls.withLock { $0 += 1 }
            return OpenCodeResolvedTarget(provider: OpenCodeResolvedProvider(id: "anthropic", displayName: "Anthropic"), modelID: "claude")
        }
        guard case .cancelled = preflight.registerWaiterAndStartIfNeeded(abortToken: .preAborted) else {
            return XCTFail("Expected .cancelled for preAborted")
        }
        XCTAssertEqual(calls.withLock { $0 }, 0)
        let cancelledTaskRes = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return preflight.registerWaiterAndStartIfNeeded(abortToken: .never)
        }.value
        guard case .cancelled = cancelledTaskRes else { return XCTFail("Expected .cancelled for cancelled Task") }
        XCTAssertEqual(calls.withLock { $0 }, 0)

        // 2. Cancelling immediately after registerWaiterAndStartIfNeeded cancels worker and tears down.
        let teardownDone = expectation(description: "worker teardown completed on early cancel")
        let p2 = OpenCodeSharedPreflight(instanceID: UUID()) {
            do {
                try await Task.sleep(for: .seconds(5))
                return OpenCodeResolvedTarget(provider: OpenCodeResolvedProvider(id: "a", displayName: "A"), modelID: "m")
            } catch {
                teardownDone.fulfill()
                throw error
            }
        }
        let abortSource = AbortEpochSource()
        let token = abortSource.issueToken()
        guard case .waiting(let wid) = p2.registerWaiterAndStartIfNeeded(abortToken: token) else {
            return XCTFail("Expected .waiting")
        }
        abortSource.bumpEpoch()
        do { _ = try await p2.awaitRegisteredWaiter(id: wid, abortToken: token); XCTFail("Expected cancelled") }
        catch let err as ProviderError { XCTAssertEqual(err, .cancelled) }
        await fulfillment(of: [teardownDone], timeout: 2.0)

        // 3. Aborting inside launcher.launch() kills subprocess immediately with zero HTTP.
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launchSource = AbortEpochSource(); let launchToken = launchSource.issueToken()
        let launcher = ScriptedOpenCodeLauncher { launchSource.bumpEpoch() }
        let transport = makeHappyTransport()
        let backend = makeBackend(dirs: dirs, launcher: launcher, transport: transport)
        do {
            for try await _ in backend.decide(request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")), abortToken: launchToken) {}
            XCTFail("Expected cancelled")
        } catch let err as ProviderError { XCTAssertEqual(err, .cancelled) }
        XCTAssertEqual(launcher.processes.first?.wasKilledImmediately, true)
        XCTAssertEqual(launcher.processes.first?.isRunning, false)
        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testCancelActiveTurnDoesNotClobberNewTurnAndStaleSessionSetThrows() async throws {
        // 1. cancelActiveTurn() paused inside detached /abort must NOT cancel or clear Turn 2.
        let (r1, d1) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r1) }
        let l1 = ScriptedOpenCodeLauncher()
        let expectedAuth = OpenCodeServerProtocol.basicAuthorizationHeader(password: testPassword)
        let sessionCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let abortCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let turn2Aborted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let turn1PromptEntered = expectation(description: "turn 1 prompt entered")
        let abortEntered = expectation(description: "abort entered")
        let releaseAbort = AsyncStream<Void>.makeStream()
        let releaseTurn1 = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))
        let t1 = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                return auth == nil ? HTTPResponseData(statusCode: 401, body: Data(), url: req.url) : HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" || path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" {
                let n = sessionCounter.withLock { v -> Int in v += 1; return v }
                return HTTPResponseData(statusCode: 200, body: Data("{\"id\":\"sess-\(n)\"}".utf8), url: req.url)
            }
            if path == "/api/session/sess-1/prompt" {
                return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"bait-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
            }
            if path == "/api/session/sess-2/prompt" {
                turn1PromptEntered.fulfill()
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let go = releaseTurn1.withLock { s -> Bool in if s.released { return true }; s.cont = cont; return false }
                    if go { cont.resume() }
                }
                return HTTPResponseData(statusCode: 200, body: Data(), url: req.url)
            }
            if path == "/api/session/sess-2/abort" {
                let n = abortCount.withLock { v -> Int in v += 1; return v }
                if n == 1 {
                    abortEntered.fulfill()
                    for await _ in releaseAbort.stream { break }
                }
                return HTTPResponseData(statusCode: 200, body: Data("{}".utf8), url: req.url)
            }
            if path == "/api/session/sess-3/abort" {
                turn2Aborted.withLock { $0 = true }
                return HTTPResponseData(statusCode: 200, body: Data("{}".utf8), url: req.url)
            }
            if path == "/api/session/sess-3/prompt" {
                return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"turn-2-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
            }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
        let b1 = makeBackend(dirs: d1, launcher: l1, transport: t1)
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        let turn1Task = Task { for try await _ in b1.decide(request: req, abortToken: .never) {} }
        await fulfillment(of: [turn1PromptEntered], timeout: 3.0)
        let cancelTask = Task { await b1.cancelActiveTurn() }
        await fulfillment(of: [abortEntered], timeout: 3.0)
        releaseTurn1.withLock { s -> CheckedContinuation<Void, Never>? in s.released = true; let c = s.cont; s.cont = nil; return c }?.resume()
        var turn2Reply: String?
        for try await event in b1.decide(request: req, abortToken: .never) {
            if case .completed(let d, _) = event { turn2Reply = d.replyText }
        }
        releaseAbort.continuation.yield(()); releaseAbort.continuation.finish()
        await cancelTask.value; _ = try? await turn1Task.value
        XCTAssertEqual(turn2Reply, "turn-2-ok")
        XCTAssertFalse(turn2Aborted.withLock { $0 })
        await b1.stopServer()

        // 2. Swapping/stopping server during /api/session creation rejects setActiveSession and sends zero stale /prompt.
        let (r2, d2) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r2) }
        let l2 = ScriptedOpenCodeLauncher()
        let sessCall = OSAllocatedUnfairLock<Int>(initialState: 0)
        let enteredTurnSess = expectation(description: "entered turn /api/session")
        let releaseSess = AsyncStream<Void>.makeStream()
        let stalePromptSent = OSAllocatedUnfairLock<Bool>(initialState: false)
        let t2 = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                return auth == nil ? HTTPResponseData(statusCode: 401, body: Data(), url: req.url) : HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" || path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" {
                let n = sessCall.withLock { v -> Int in v += 1; return v }
                if n == 2 {
                    enteredTurnSess.fulfill()
                    for await _ in releaseSess.stream { break }
                    return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-stale"}"#.utf8), url: req.url)
                }
                return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-ok"}"#.utf8), url: req.url)
            }
            if path == "/api/session/sess-stale/prompt" {
                stalePromptSent.withLock { $0 = true }
                return HTTPResponseData(statusCode: 200, body: Data(), url: req.url)
            }
            if path == "/api/session/sess-ok/prompt" {
                return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"bait-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
            }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
        let b2 = makeBackend(dirs: d2, launcher: l2, transport: t2)
        let staleTurn = Task { () -> ProviderError? in
            do { for try await _ in b2.decide(request: req, abortToken: .never) {}; return nil }
            catch let err as ProviderError { return err }
            catch { return nil }
        }
        await fulfillment(of: [enteredTurnSess], timeout: 3.0)
        await b2.stopServer()
        let secondReady = await b2.probeReadiness()
        XCTAssertEqual(secondReady, .ready)
        releaseSess.continuation.yield(()); releaseSess.continuation.finish()
        let staleErr = await staleTurn.value
        XCTAssertEqual(staleErr, .cancelled)
        XCTAssertFalse(stalePromptSent.withLock { $0 })
        XCTAssertTrue(l2.processes[1].isRunning)
        await b2.stopServer()
    }

    func testProvenanceRemainsUnverifiedUntilFullPreflightPasses() async throws {
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher()
        let expectedAuth = OpenCodeServerProtocol.basicAuthorizationHeader(password: testPassword)
        let enteredBait = expectation(description: "entered bait after /api/provider")
        let releaseBait = AsyncStream<Void>.makeStream()
        let shouldFailBait = OSAllocatedUnfairLock<Bool>(initialState: false)
        let transport = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                return auth == nil ? HTTPResponseData(statusCode: 401, body: Data(), url: req.url) : HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" || path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" { return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-1"}"#.utf8), url: req.url) }
            if path == "/api/session/sess-1/prompt" {
                if shouldFailBait.withLock({ $0 }) {
                    return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"tool-invocation","toolName":"bash"}]}"#.utf8), url: req.url)
                }
                enteredBait.fulfill()
                for await _ in releaseBait.stream { break }
                return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"bait-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
            }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
        let backend = makeBackend(dirs: dirs, launcher: launcher, transport: transport)
        let before = await backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertTrue(before.brainLabel.contains("Unverified"))
        XCTAssertFalse(before.brainLabel.contains("claude-sonnet-4-5"))

        let probeTask = Task { await backend.probeReadiness() }
        await fulfillment(of: [enteredBait], timeout: 3.0)
        let midPreflight = await backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertTrue(midPreflight.brainLabel.contains("Unverified"))
        XCTAssertFalse(midPreflight.brainLabel.contains("Anthropic"))

        releaseBait.continuation.yield(()); releaseBait.continuation.finish()
        let readiness = await probeTask.value
        XCTAssertEqual(readiness, .ready)
        let afterPass = await backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertEqual(afterPass.brainLabel, "OpenCode (127.0.0.1) -> Anthropic/claude-sonnet-4-5")

        await backend.stopServer()
        let afterStop = await backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertTrue(afterStop.brainLabel.contains("Unverified"))

        shouldFailBait.withLock { $0 = true }
        let failReadiness = await backend.probeReadiness()
        XCTAssertEqual(failReadiness, .unavailable(.runtimeMissingOrInvalid))
        let afterFail = await backend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertTrue(afterFail.brainLabel.contains("Unverified"))
    }

    func testPostPreflightOwnershipAndPIDLossBlocksTurnAndAbortRequests() async throws {
        // 1. Loopback ownership loss after preflight blocks /api/session turn request and kills subprocess.
        let (r1, d1) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r1) }
        let l1 = ScriptedOpenCodeLauncher(); let t1 = makeHappyTransport()
        let ownership = MutableLoopbackOwnershipVerifier()
        let b1 = makeBackend(dirs: d1, ownershipVerifier: ownership, launcher: l1, transport: t1)
        let readiness1 = await b1.probeReadiness()
        XCTAssertEqual(readiness1, .ready)
        let countBeforeTurn = t1.recordedRequests.count
        ownership.setOwned(false)
        do {
            for try await _ in b1.decide(request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")), abortToken: .never) {}
            XCTFail("Expected modelUnavailable after ownership loss")
        } catch let err as ProviderError {
            XCTAssertEqual(err, .modelUnavailable(.runtimeMissingOrInvalid))
        }
        XCTAssertEqual(t1.recordedRequests.count, countBeforeTurn)
        XCTAssertEqual(l1.processes.first?.wasKilledImmediately, true)

        // 2. PID/CDHash verification loss during active turn blocks detached /abort and kills subprocess.
        let (r2, d2) = try makeDirs(); defer { try? FileManager.default.removeItem(at: r2) }
        let l2 = ScriptedOpenCodeLauncher()
        let verifier = MutableOpenCodeVerifier()
        let expectedAuth = OpenCodeServerProtocol.basicAuthorizationHeader(password: testPassword)
        let promptCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let enteredTurn = expectation(description: "entered live turn")
        let abortSent = OSAllocatedUnfairLock<Bool>(initialState: false)
        let t2 = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                return auth == nil ? HTTPResponseData(statusCode: 401, body: Data(), url: req.url) : HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" || path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" { return HTTPResponseData(statusCode: 200, body: Data(#"{"id":"sess-1"}"#.utf8), url: req.url) }
            if path == "/api/session/sess-1/abort" {
                abortSent.withLock { $0 = true }
                return HTTPResponseData(statusCode: 200, body: Data("{}".utf8), url: req.url)
            }
            if path == "/api/session/sess-1/prompt" {
                let c = promptCounter.withLock { v -> Int in let cur = v; v += 1; return cur }
                if c == 0 {
                    return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"bait-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
                }
                enteredTurn.fulfill()
                try await Task.sleep(for: .seconds(5))
                return HTTPResponseData(statusCode: 200, body: Data(), url: req.url)
            }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
        let b2 = makeBackend(dirs: d2, verifier: verifier, launcher: l2, transport: t2)
        let turnTask = Task {
            for try await _ in b2.decide(request: DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi")), abortToken: .never) {}
        }
        await fulfillment(of: [enteredTurn], timeout: 3.0)
        verifier.setLiveValid(false)
        await b2.cancelActiveTurn()
        _ = try? await turnTask.value
        XCTAssertFalse(abortSent.withLock { $0 })
        XCTAssertEqual(l2.processes.first?.wasKilledImmediately, true)
    }

    func testRound3_PreflightRaceOuterToolDetectionAndFIFORejection() async throws {
        // M4B-B8: registerWaiter -> abort -> worker finishes -> awaitRegisteredWaiter still throws .cancelled.
        let gate = AsyncStream<Void>.makeStream()
        let workerDone = expectation(description: "worker finished before awaitRegisteredWaiter")
        let p = OpenCodeSharedPreflight(instanceID: UUID(), onFinishForTesting: { workerDone.fulfill() }) {
            for await _ in gate.stream { break }
            return OpenCodeResolvedTarget(provider: OpenCodeResolvedProvider(id: "a", displayName: "A"), modelID: "m")
        }
        let abortSrc = AbortEpochSource()
        let token = abortSrc.issueToken()
        guard case .waiting(let wid) = p.registerWaiterAndStartIfNeeded(abortToken: token) else {
            return XCTFail("Expected .waiting")
        }
        abortSrc.bumpEpoch()
        gate.continuation.yield(()); gate.continuation.finish()
        await fulfillment(of: [workerDone], timeout: 2.0)
        do {
            _ = try await p.awaitRegisteredWaiter(id: wid, abortToken: token)
            XCTFail("Expected ProviderError.cancelled after abort + finish race")
        } catch let err as ProviderError {
            XCTAssertEqual(err, .cancelled)
        }

        // Outer forbidden tool call alongside valid inner data decision must fail closed (JSON & SSE).
        let outerToolJSON = #"{"toolCalls":[{"name":"bash"}],"data":{"parts":[{"type":"text","text":"preflight-ok"}]}}"#
        let jsonParsed = OpenCodeServerProtocol.parsePromptResponse(data: Data(outerToolJSON.utf8), contentType: "application/json")
        XCTAssertTrue(jsonParsed.forbiddenToolDetected)
        let sseParsed = OpenCodeServerProtocol.parsePromptResponse(data: Data("data: \(outerToolJSON)\n\n".utf8), contentType: "text/event-stream")
        XCTAssertTrue(sseParsed.forbiddenToolDetected)

        // Real FIFO executable path must be rejected without blocking.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-oc-fifo-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let fifoPath = dir.appendingPathComponent("opencode").path
        XCTAssertEqual(Darwin.mkfifo(fifoPath, 0o700), 0)
        let start = Date()
        let verifier = CLIBinarySignatureVerifier()
        XCTAssertFalse(verifier.verifyOpenCode(explicitPath: fifoPath).isValidOfficialSignature)
        XCTAssertNil(verifier.captureVerifiedBinaryIdentity(atPath: fifoPath))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
    }

    func testRound4_MultiLineSSEAndGenerationalTurnSerialization() async throws {
        // Multi-line SSE data: lines (LF and CRLF) must be joined before JSON inspection.
        let multiLF = "data: {\"data\":{\"parts\":[{\"type\":\"text\",\"text\":\"preflight-ok\"}]},\ndata:  \"toolCalls\":[{\"name\":\"bash\"}]}\n\n"
        XCTAssertTrue(OpenCodeServerProtocol.parsePromptResponse(data: Data(multiLF.utf8), contentType: "text/event-stream").forbiddenToolDetected)
        let multiCRLF = "data: {\"data\":{\"parts\":[{\"type\":\"text\",\"text\":\"preflight-ok\"}]},\r\ndata: \"toolCalls\":[{\"name\":\"bash\"}]}\r\n\r\n"
        XCTAssertTrue(OpenCodeServerProtocol.parsePromptResponse(data: Data(multiCRLF.utf8), contentType: "text/event-stream").forbiddenToolDetected)
        // Multi-line SSE without trailing blank line still flushes at EOF.
        let multiEOF = "data: {\"data\":{\"parts\":[{\"type\":\"text\",\"text\":\"preflight-ok\"}]},\ndata: \"toolName\":\"bash\"}"
        XCTAssertTrue(OpenCodeServerProtocol.parsePromptResponse(data: Data(multiEOF.utf8), contentType: "text/event-stream").forbiddenToolDetected)
        // Whitespace-only line is NOT an SSE event delimiter and must not split a multi-line JSON event.
        let multiWS = "data: {\"data\":{\"parts\":[{\"type\":\"text\",\"text\":\"preflight-ok\"}]},\n   \ndata: \"toolCalls\":[{\"name\":\"bash\"}]}\n\n"
        XCTAssertTrue(OpenCodeServerProtocol.parsePromptResponse(data: Data(multiWS.utf8), contentType: "text/event-stream").forbiddenToolDetected)
        // Optional leading UTF-8 BOM must not prevent parsing the first data: line.
        let bomSSE = "\u{FEFF}data: {\"data\":{\"parts\":[{\"type\":\"text\",\"text\":\"preflight-ok\"}]},\"toolCalls\":[{\"name\":\"bash\"}]}\n\n"
        XCTAssertTrue(OpenCodeServerProtocol.parsePromptResponse(data: Data(bomSSE.utf8), contentType: "text/event-stream").forbiddenToolDetected)
        // Valid multi-line text-only SSE still decodes text cleanly.
        let validMulti = "data: {\"parts\":[{\"type\":\"text\",\ndata:\"text\":\"hello\"}]}\n\n"
        let validParsed = OpenCodeServerProtocol.parsePromptResponse(data: Data(validMulti.utf8), contentType: "text/event-stream")
        XCTAssertFalse(validParsed.forbiddenToolDetected)
        XCTAssertEqual(validParsed.text, "hello")

        // Generational Turn A/B/C: Turn B must not cancel Turn C after Turn A exits.
        let (root, dirs) = try makeDirs(); defer { try? FileManager.default.removeItem(at: root) }
        let launcher = ScriptedOpenCodeLauncher()
        let expectedAuth = OpenCodeServerProtocol.basicAuthorizationHeader(password: testPassword)
        let sessCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let promptCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let turnAEntered = expectation(description: "OpenCode turn A entered prompt")
        let waitB = expectation(description: "OpenCode turn B waiting on turn A")
        let waitC = expectation(description: "OpenCode turn C waiting on turn A")
        let fulfilledTokens = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])
        let releaseGate = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(initialState: (false, nil))
        let transport = ScriptedOpenCodeTransport { req in
            let path = req.url?.path ?? ""; let auth = req.value(forHTTPHeaderField: "Authorization")
            if path == "/api/config" {
                return auth == nil ? HTTPResponseData(statusCode: 401, body: Data(), url: req.url) : HTTPResponseData(statusCode: 200, body: Data(OpenCodeServerProtocol.denyAllConfigJSONString.utf8), url: req.url)
            }
            guard auth == expectedAuth else { return HTTPResponseData(statusCode: 401, body: Data(), url: req.url) }
            if path == "/api/mcp" || path == "/api/permission/request" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[]}"#.utf8), url: req.url) }
            if path == "/api/provider" { return HTTPResponseData(statusCode: 200, body: Data(#"{"data":[{"id":"anthropic","name":"Anthropic","authenticated":true}]}"#.utf8), url: req.url) }
            if path == "/api/session" {
                let n = sessCounter.withLock { v -> Int in v += 1; return v }
                return HTTPResponseData(statusCode: 200, body: Data("{\"id\":\"sess-\(n)\"}".utf8), url: req.url)
            }
            if path == "/api/session/sess-1/prompt" {
                return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"bait-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
            }
            if path.hasSuffix("/prompt") {
                let n = promptCounter.withLock { v -> Int in v += 1; return v }
                if n == 1 {
                    turnAEntered.fulfill()
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let go = releaseGate.withLock { s -> Bool in if s.released { return true }; s.cont = cont; return false }
                        if go { cont.resume() }
                    }
                    return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"turn-a\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
                }
                return HTTPResponseData(statusCode: 200, body: Data(#"{"parts":[{"type":"text","text":"{\"mode\":\"done\",\"replyText\":\"turn-c-ok\",\"annotations\":null,\"action\":null}"}]}"#.utf8), url: req.url)
            }
            if path.hasSuffix("/abort") { return HTTPResponseData(statusCode: 200, body: Data("{}".utf8), url: req.url) }
            return HTTPResponseData(statusCode: 404, body: Data(), url: req.url)
        }
        let backend = makeBackend(dirs: dirs, launcher: launcher, transport: transport)
        await backend.setOnWaitingForPriorTurnForTesting { token in
            let isNew = fulfilledTokens.withLock { $0.insert(token).inserted }
            guard isNew else { return }
            if token == 2 { waitB.fulfill() } else if token == 3 { waitC.fulfill() }
        }
        let req = DecisionRequest(snapshotEpoch: 1, payload: PromptPayload(systemContract: "s", userUtterance: "hi"))
        @Sendable func runTurn() async throws -> [DecisionStreamEvent] {
            var events: [DecisionStreamEvent] = []
            for try await event in backend.decide(request: req, abortToken: .never) { events.append(event) }
            return events
        }
        let taskA = Task { try await runTurn() }
        await fulfillment(of: [turnAEntered], timeout: 3.0)
        let taskB = Task { try await runTurn() }
        await fulfillment(of: [waitB], timeout: 2.0)
        let taskC = Task { try await runTurn() }
        await fulfillment(of: [waitC], timeout: 2.0)
        releaseGate.withLock { s -> CheckedContinuation<Void, Never>? in s.released = true; let c = s.cont; s.cont = nil; return c }?.resume()

        do { _ = try await taskA.value; XCTFail("Expected A cancelled") } catch let err as ProviderError { XCTAssertEqual(err, .cancelled) }
        do { _ = try await taskB.value; XCTFail("Expected B cancelled") } catch let err as ProviderError { XCTAssertEqual(err, .cancelled) }
        let eventsC = try await taskC.value
        guard case .completed(let d, _)? = eventsC.last else { return XCTFail("Expected C completed") }
        XCTAssertEqual(d.replyText, "turn-c-ok")
        XCTAssertEqual(promptCounter.withLock { $0 }, 2)
        await backend.stopServer()
    }
}
