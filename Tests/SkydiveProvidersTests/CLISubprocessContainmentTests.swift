import Darwin
import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest

final class CLISubprocessContainmentTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-cli-containment-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return root
    }

    func testEnvironmentBuilderAllowlistsBaseKeysScrubsSecretsAndIsolatesTargetDir() {
        let fakeHostEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/tmp/fake-home",
            "USER": "tester",
            "LANG": "en_US.UTF-8",
            "TMPDIR": "/tmp/fake-tmp",
            "ANTHROPIC_API_KEY": "test-dummy-anthropic-key",
            "ANTHROPIC_AUTH_TOKEN": "test-dummy-anthropic-auth-token",
            "CLAUDE_CODE_OAUTH_TOKEN": "test-dummy-oauth-token",
            "OPENAI_API_KEY": "test-dummy-openai-key",
            "GEMINI_API_KEY": "test-dummy-gemini-key",
            "GOOGLE_API_KEY": "test-dummy-google-key",
            "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/fake-creds.json",
            "UNRELATED_SECRET": "must-not-leak",
            "CODEX_HOME": "/tmp/wrong-codex-home",
            "CLAUDE_CONFIG_DIR": "/tmp/wrong-claude-dir"
        ]

        let codexDir = URL(fileURLWithPath: "/tmp/isolated-codex", isDirectory: true)
        let codexEnv = CLISubprocessEnvironmentBuilder.build(
            for: .codexCLI,
            isolatedRuntimeDirectory: codexDir,
            hostEnvironment: fakeHostEnv
        )
        XCTAssertEqual(codexEnv["CODEX_HOME"], codexDir.path)
        XCTAssertNil(codexEnv["CLAUDE_CONFIG_DIR"])
        XCTAssertEqual(codexEnv["NO_COLOR"], "1")
        XCTAssertEqual(codexEnv["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(codexEnv["HOME"], "/tmp/fake-home")
        XCTAssertEqual(codexEnv["USER"], "tester")
        XCTAssertEqual(codexEnv["LANG"], "en_US.UTF-8")
        XCTAssertEqual(codexEnv["TMPDIR"], "/tmp/fake-tmp")
        for forbidden in [
            "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
            "OPENAI_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY",
            "GOOGLE_APPLICATION_CREDENTIALS", "UNRELATED_SECRET"
        ] {
            XCTAssertNil(codexEnv[forbidden], "Expected \(forbidden) to be scrubbed from Codex subprocess env")
        }

        let claudeDir = URL(fileURLWithPath: "/tmp/isolated-claude", isDirectory: true)
        let claudeEnv = CLISubprocessEnvironmentBuilder.build(
            for: .claudeCodeCLI,
            isolatedRuntimeDirectory: claudeDir,
            hostEnvironment: fakeHostEnv
        )
        XCTAssertEqual(claudeEnv["CLAUDE_CONFIG_DIR"], claudeDir.path)
        XCTAssertNil(claudeEnv["CODEX_HOME"])
        XCTAssertNil(claudeEnv["ANTHROPIC_API_KEY"])
        XCTAssertNil(claudeEnv["ANTHROPIC_AUTH_TOKEN"])
        XCTAssertNil(claudeEnv["CLAUDE_CODE_OAUTH_TOKEN"])
        XCTAssertNil(claudeEnv["OPENAI_API_KEY"])
    }

    func testIsolatedDirectoriesProvision0700TightenLooseModeAndRejectSymlinks() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let dirs = CLIIsolatedRuntimeDirectories(
            codexRuntimeHome: root.appendingPathComponent("codex-runtime-home", isDirectory: true),
            claudeRuntimeConfig: root.appendingPathComponent("claude-runtime-config", isDirectory: true),
            emptyWorkdir: root.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: root.appendingPathComponent("ephemeral-roi", isDirectory: true)
        )

        // Provision missing dir as 0700
        try dirs.ensureIsolatedDirectory(dirs.codexRuntimeHome)
        var st = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(dirs.codexRuntimeHome.path, &st), 0)
        XCTAssertEqual(UInt16(st.st_mode & 0o777), 0o700)

        // Tighten loose 0755 dir back to 0700
        try FileManager.default.createDirectory(
            at: dirs.claudeRuntimeConfig,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        _ = Darwin.chmod(dirs.claudeRuntimeConfig.path, mode_t(0o755))
        try dirs.ensureIsolatedDirectory(dirs.claudeRuntimeConfig)
        XCTAssertEqual(Darwin.lstat(dirs.claudeRuntimeConfig.path, &st), 0)
        XCTAssertEqual(UInt16(st.st_mode & 0o777), 0o700)

        // Reject symlink leaf
        let realTarget = root.appendingPathComponent("real-target", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let symlinkURL = root.appendingPathComponent("symlink-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: realTarget)
        XCTAssertThrowsError(try dirs.ensureIsolatedDirectory(symlinkURL)) { error in
            XCTAssertEqual(error as? CLISubprocessError, .symbolicLinkRejected(symlinkURL.path))
        }

        // M4A-B11: Reject symlinked ancestor for both existing and missing leaf
        let existingUnderSymlink = symlinkURL.appendingPathComponent("existing-child", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget.appendingPathComponent("existing-child"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try dirs.ensureIsolatedDirectory(existingUnderSymlink)) { error in
            XCTAssertEqual(error as? CLISubprocessError, .symbolicLinkRejected(symlinkURL.path))
        }
        let missingUnderSymlink = symlinkURL.appendingPathComponent("missing-child", isDirectory: true)
        XCTAssertThrowsError(try dirs.ensureIsolatedDirectory(missingUnderSymlink)) { error in
            XCTAssertEqual(error as? CLISubprocessError, .symbolicLinkRejected(symlinkURL.path))
        }

        // M4A-B11: Reject group/world-writable user-owned ancestor
        let looseAncestor = root.appendingPathComponent("loose-ancestor", isDirectory: true)
        try FileManager.default.createDirectory(at: looseAncestor, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o777])
        _ = Darwin.chmod(looseAncestor.path, mode_t(0o777))
        let leafUnderLoose = looseAncestor.appendingPathComponent("leaf", isDirectory: true)
        XCTAssertThrowsError(try dirs.ensureIsolatedDirectory(leafUnderLoose)) { error in
            if case .unsafePermissions(let path, let mode) = error as? CLISubprocessError {
                XCTAssertEqual(path, looseAncestor.path)
                XCTAssertEqual(mode, 0o777)
            } else {
                XCTFail("Expected unsafePermissions, got \(error)")
            }
        }

        // Reject non-directory file
        let regularFile = root.appendingPathComponent("not-a-dir", isDirectory: false)
        try Data("x".utf8).write(to: regularFile)
        XCTAssertThrowsError(try dirs.ensureIsolatedDirectory(regularFile)) { error in
            XCTAssertEqual(error as? CLISubprocessError, .notADirectory(regularFile.path))
        }

        // M4A-B11: Per-process fresh empty 0700 workdir created empty and removed on cleanupNow / deinit
        let handle1 = try dirs.allocateFreshEmptyWorkdir()
        XCTAssertEqual(Darwin.lstat(handle1.directoryURL.path, &st), 0)
        XCTAssertEqual(UInt16(st.st_mode & 0o777), 0o700)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: handle1.directoryURL.path).isEmpty)
        XCTAssertTrue(handle1.cleanupNow())
        XCTAssertTrue(handle1.isCleanedUp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: handle1.directoryURL.path))

        var scopedWorkdirPath = ""
        do {
            let scoped = try dirs.allocateFreshEmptyWorkdir()
            scopedWorkdirPath = scoped.directoryURL.path
            XCTAssertTrue(FileManager.default.fileExists(atPath: scopedWorkdirPath))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: scopedWorkdirPath))
    }

    func testEphemeralROIScratchCreates0600UnlinksWithRetryAndIsolatesSessions() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let dirs = CLIIsolatedRuntimeDirectories(
            codexRuntimeHome: root.appendingPathComponent("codex-runtime-home", isDirectory: true),
            claudeRuntimeConfig: root.appendingPathComponent("claude-runtime-config", isDirectory: true),
            emptyWorkdir: root.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: root.appendingPathComponent("ephemeral-roi", isDirectory: true)
        )
        let manager1 = EphemeralROIScratchManager(directories: dirs)
        let manager2 = EphemeralROIScratchManager(directories: dirs)

        // Explicit unlink + 0600 verification
        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let handle = try manager1.writeEphemeralPNG(samplePNG)
        var st = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(handle.fileURL.path, &st), 0)
        XCTAssertEqual(UInt16(st.st_mode & 0o777), 0o600)
        XCTAssertTrue(handle.unlinkNow())
        XCTAssertTrue(handle.isUnlinked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: handle.fileURL.path))

        // Deinit unlink verification
        var deinitPath = ""
        do {
            let scoped = try manager1.writeEphemeralPNG(samplePNG)
            deinitPath = scoped.fileURL.path
            XCTAssertTrue(FileManager.default.fileExists(atPath: deinitPath))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: deinitPath))

        // M4A-B12: Failed unlink keeps isUnlinked=false and records errno; retries succeed on deinit/next call
        var retryPath = ""
        let sessionDir = manager1.sessionDirectoryURL
        do {
            let failingHandle = try manager1.writeEphemeralPNG(samplePNG)
            retryPath = failingHandle.fileURL.path
            XCTAssertEqual(Darwin.chmod(sessionDir.path, mode_t(0o500)), 0)
            let firstAttempt = failingHandle.unlinkNow()
            XCTAssertFalse(firstAttempt)
            XCTAssertFalse(failingHandle.isUnlinked)
            XCTAssertEqual(failingHandle.lastUnlinkErrorCode, EACCES)
            XCTAssertEqual(Darwin.chmod(sessionDir.path, mode_t(0o700)), 0)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: retryPath))

        // M4A-B12: Concurrent active session PNG is never swept by another session; orphaned dir is swept
        let liveHandle = try manager1.writeEphemeralPNG(samplePNG)
        defer { _ = liveHandle.unlinkNow() }
        let orphanDir = dirs.ephemeralROIDir.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let orphanPNG = orphanDir.appendingPathComponent("orphan.png")
        try samplePNG.write(to: orphanPNG)

        // Startup sweep removes direct stale regular .png + orphaned dir PNG, refuses symlinks & active sessions
        let stalePNG = dirs.ephemeralROIDir.appendingPathComponent("stale.png")
        try samplePNG.write(to: stalePNG)
        let victimOutside = root.appendingPathComponent("keep-me.png")
        try samplePNG.write(to: victimOutside)
        let symlinkPNG = dirs.ephemeralROIDir.appendingPathComponent("evil-link.png")
        try FileManager.default.createSymbolicLink(at: symlinkPNG, withDestinationURL: victimOutside)

        let sweptCount = try manager2.sweepStalePNGFiles()
        XCTAssertEqual(sweptCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePNG.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanPNG.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveHandle.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimOutside.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlinkPNG.path))
    }

    func testSignatureVerifierDeveloperIDRequirementAdHocAndRunningPID() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        // M4A-B1: Explicit Developer ID SecRequirement string format
        let req = CLIBinarySignatureVerifier.developerIDRequirementString(
            teamIdentifier: "2DC432GLL2",
            signingIdentifier: "codex"
        )
        XCTAssertEqual(
            req,
            "anchor apple generic and identifier \"codex\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"2DC432GLL2\""
        )

        let verifier = CLIBinarySignatureVerifier()

        // Unsigned temp script/file fails closed
        let unsignedFile = root.appendingPathComponent("fake-codex")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: unsignedFile)
        _ = Darwin.chmod(unsignedFile.path, mode_t(0o755))
        let unsignedResult = verifier.verifyExecutable(
            atPath: unsignedFile.path,
            expectedTeamID: "2DC432GLL2",
            expectedIdentifier: "codex"
        )
        XCTAssertFalse(unsignedResult.isValidOfficialSignature)
        XCTAssertNotNil(unsignedResult.diagnosticMessage)

        // M4A-B1: Ad-hoc signed copy of /usr/bin/true rejected
        let adHocCopy = root.appendingPathComponent("adhoc-codex")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: adHocCopy)
        let signProc = Process()
        signProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signProc.arguments = ["--force", "--sign", "-", adHocCopy.path]
        try signProc.run()
        signProc.waitUntilExit()
        if signProc.terminationStatus == 0 {
            let adHocResult = verifier.verifyExecutable(
                atPath: adHocCopy.path,
                expectedTeamID: "2DC432GLL2",
                expectedIdentifier: "codex"
            )
            XCTAssertFalse(adHocResult.isValidOfficialSignature)
            XCTAssertNotNil(adHocResult.diagnosticMessage)
        }

        // Real signed Apple binary (/usr/bin/true) has wrong Team ID & signing identifier -> rejected
        let wrongTeamCodex = verifier.verifyExecutable(
            atPath: "/usr/bin/true",
            expectedTeamID: "2DC432GLL2",
            expectedIdentifier: "codex"
        )
        XCTAssertFalse(wrongTeamCodex.isValidOfficialSignature)
        XCTAssertNotNil(wrongTeamCodex.diagnosticMessage)

        let wrongTeamClaude = verifier.verifyExecutable(
            atPath: "/usr/bin/true",
            expectedTeamID: "Q6L2SF6YDW",
            expectedIdentifier: "com.anthropic.claude-code"
        )
        XCTAssertFalse(wrongTeamClaude.isValidOfficialSignature)
        XCTAssertNotNil(wrongTeamClaude.diagnosticMessage)

        // M4A-B2: Running-PID verification rejects invalid PIDs and wrong-team live child
        XCTAssertFalse(verifier.verifyRunningProcess(pid: 0, kind: .codexCLI).isValidOfficialSignature)
        XCTAssertFalse(verifier.verifyRunningProcess(pid: -1, kind: .claudeCodeCLI).isValidOfficialSignature)

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["5"]
        try sleeper.run()
        defer { if sleeper.isRunning { _ = Darwin.kill(sleeper.processIdentifier, SIGKILL) } }
        let liveResult = verifier.verifyRunningProcess(pid: sleeper.processIdentifier, kind: .codexCLI)
        XCTAssertFalse(liveResult.isValidOfficialSignature)
        XCTAssertNotNil(liveResult.diagnosticMessage)
    }

    func testNextLineCancellationUnblocksAndKillsTermIgnoringChild() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let launcher = FoundationCLISubprocessLauncher()
        let proc = try launcher.launch(
            CLISubprocessLaunchConfiguration(
                executablePath: "/bin/sh",
                arguments: ["-c", "trap '' TERM; sleep 60"],
                workingDirectoryURL: root,
                environment: ["PATH": "/usr/bin:/bin"]
            )
        )
        let pid = try XCTUnwrap(proc.processIdentifier)
        let startedAt = Date()
        let readerTask = Task {
            await proc.nextLine()
        }
        try await Task.sleep(for: .milliseconds(80))
        readerTask.cancel()
        let result = await readerTask.value
        XCTAssertNil(result)
        let unblockElapsed = Date().timeIntervalSince(startedAt)
        XCTAssertLessThan(unblockElapsed, 1.0, "nextLine() must unblock promptly on cancellation")

        // Child ignores SIGTERM; bounded grace must SIGKILL it shortly after 250ms.
        let exitCode = await proc.waitForExit()
        XCTAssertNotEqual(exitCode, 0)
        XCTAssertFalse(proc.isRunning)
        XCTAssertEqual(Darwin.kill(pid, 0), -1)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2.5)
    }

    func testWriteLineCancellationAndTimeoutAndBoundedWaitForExit() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let largePayload = String(repeating: "A", count: 512_000)

        // M4A-B7: Cancelled writeLine unblocks promptly and kills child that stops reading stdin.
        let cancelLauncher = FoundationCLISubprocessLauncher(writeTimeoutSeconds: 5.0, waitForExitTimeoutSeconds: 1.0)
        let cancelProc = try cancelLauncher.launch(
            CLISubprocessLaunchConfiguration(
                executablePath: "/bin/sh",
                arguments: ["-c", "trap '' TERM; sleep 60"],
                workingDirectoryURL: root,
                environment: ["PATH": "/usr/bin:/bin"]
            )
        )
        let cancelPID = try XCTUnwrap(cancelProc.processIdentifier)
        let cancelStart = Date()
        let writeTask = Task { try await cancelProc.writeLine(largePayload) }
        try await Task.sleep(for: .milliseconds(80))
        writeTask.cancel()
        do {
            try await writeTask.value
            XCTFail("Expected writeLine cancellation to throw")
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 1.0)
        _ = await cancelProc.waitForExit()
        XCTAssertEqual(Darwin.kill(cancelPID, 0), -1)

        // M4A-B7 (R4): Dropping the subprocess handle immediately after writeLine cancellation still sends SIGKILL.
        var droppedPID: pid_t = 0
        do {
            let dropProc = try cancelLauncher.launch(
                CLISubprocessLaunchConfiguration(
                    executablePath: "/bin/sh",
                    arguments: ["-c", "trap '' TERM; sleep 60"],
                    workingDirectoryURL: root,
                    environment: ["PATH": "/usr/bin:/bin"]
                )
            )
            droppedPID = try XCTUnwrap(dropProc.processIdentifier)
            let dropTask = Task { try await dropProc.writeLine(largePayload) }
            try await Task.sleep(for: .milliseconds(80))
            dropTask.cancel()
            do { try await dropTask.value } catch {}
        }
        var reaped = false
        for _ in 0..<40 {
            if Darwin.kill(droppedPID, 0) != 0 { reaped = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(reaped, "Expected SIGKILL to reap TERM-ignoring child even after handle was released")

        // M4A-B7: writeLine deadline times out and kills child that stops reading stdin.
        let timeoutLauncher = FoundationCLISubprocessLauncher(writeTimeoutSeconds: 0.25, waitForExitTimeoutSeconds: 0.25)
        let timeoutProc = try timeoutLauncher.launch(
            CLISubprocessLaunchConfiguration(
                executablePath: "/bin/sh",
                arguments: ["-c", "trap '' TERM; sleep 60"],
                workingDirectoryURL: root,
                environment: ["PATH": "/usr/bin:/bin"]
            )
        )
        let timeoutPID = try XCTUnwrap(timeoutProc.processIdentifier)
        let timeoutStart = Date()
        do {
            try await timeoutProc.writeLine(largePayload)
            XCTFail("Expected writeLine timeout error")
        } catch let err as CLISubprocessError {
            if case .ioFailure(let msg) = err {
                XCTAssertTrue(msg.lowercased().contains("timed out"))
            } else {
                XCTFail("Unexpected CLISubprocessError: \(err)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(timeoutStart), 1.5)
        XCTAssertEqual(Darwin.kill(timeoutPID, 0), -1)

        // M4A-B7: Child closing stdout while staying alive cannot hang waitForExit (deadline & cancel).
        let stdoutCloseProc = try timeoutLauncher.launch(
            CLISubprocessLaunchConfiguration(
                executablePath: "/bin/sh",
                arguments: ["-c", "exec >/dev/null; trap '' TERM; sleep 60"],
                workingDirectoryURL: root,
                environment: ["PATH": "/usr/bin:/bin"]
            )
        )
        let closePID = try XCTUnwrap(stdoutCloseProc.processIdentifier)
        let waitStart = Date()
        let boundedExit = await stdoutCloseProc.waitForExit()
        XCTAssertNotEqual(boundedExit, 0)
        XCTAssertLessThan(Date().timeIntervalSince(waitStart), 1.5)
        XCTAssertEqual(Darwin.kill(closePID, 0), -1)

        let waitCancelLauncher = FoundationCLISubprocessLauncher(writeTimeoutSeconds: 5.0, waitForExitTimeoutSeconds: 10.0)
        let waitCancelProc = try waitCancelLauncher.launch(
            CLISubprocessLaunchConfiguration(
                executablePath: "/bin/sh",
                arguments: ["-c", "exec >/dev/null; trap '' TERM; sleep 60"],
                workingDirectoryURL: root,
                environment: ["PATH": "/usr/bin:/bin"]
            )
        )
        let waitCancelPID = try XCTUnwrap(waitCancelProc.processIdentifier)
        let wcStart = Date()
        let waitTask = Task { await waitCancelProc.waitForExit() }
        try await Task.sleep(for: .milliseconds(80))
        waitTask.cancel()
        let wcExit = await waitTask.value
        XCTAssertNotEqual(wcExit, 0)
        XCTAssertLessThan(Date().timeIntervalSince(wcStart), 1.5)
        XCTAssertEqual(Darwin.kill(waitCancelPID, 0), -1)
    }

    func testCrossProcessROISessionFlockProtection() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let dirs = CLIIsolatedRuntimeDirectories(
            codexRuntimeHome: root.appendingPathComponent("codex-runtime-home", isDirectory: true),
            claudeRuntimeConfig: root.appendingPathComponent("claude-runtime-config", isDirectory: true),
            emptyWorkdir: root.appendingPathComponent("empty-workdir", isDirectory: true),
            ephemeralROIDir: root.appendingPathComponent("ephemeral-roi", isDirectory: true)
        )
        let manager1 = EphemeralROIScratchManager(directories: dirs)
        let manager2 = EphemeralROIScratchManager(directories: dirs)
        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // Direction 1: Swift holds .session.lock -> separate OS process sees EWOULDBLOCK.
        let handle = try manager1.writeEphemeralPNG(samplePNG)
        let lockPath = manager1.sessionDirectoryURL.appendingPathComponent(".session.lock").path
        let probeProc = Process()
        probeProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        probeProc.arguments = [
            "-c",
            "import fcntl, os, sys; fd = os.open(sys.argv[1], os.O_RDWR); " +
            "fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)" ,
            lockPath
        ]
        probeProc.standardError = Pipe()
        try probeProc.run()
        probeProc.waitUntilExit()
        XCTAssertNotEqual(probeProc.terminationStatus, 0, "Second process must fail LOCK_EX|LOCK_NB on active ROI session lock")
        XCTAssertTrue(handle.unlinkNow())

        // Direction 2: Separate OS process holds .session.lock -> Swift sweep skips active PNG, sweeps after exit.
        let remoteSessionDir = dirs.ephemeralROIDir.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        let remotePNG = remoteSessionDir.appendingPathComponent("active.png")
        let remoteLock = remoteSessionDir.appendingPathComponent(".session.lock")
        let holder = Process()
        let holderIn = Pipe()
        let holderOut = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = [
            "-c",
            "import fcntl, os, sys; os.makedirs(sys.argv[1], mode=0o700, exist_ok=True); " +
            "fd = os.open(sys.argv[2], os.O_CREAT | os.O_RDWR, 0o600); " +
            "fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); " +
            "open(sys.argv[3], 'wb').write(b'\\x89PNG'); " +
            "sys.stdout.write('LOCKED\\n'); sys.stdout.flush(); sys.stdin.read()",
            remoteSessionDir.path, remoteLock.path, remotePNG.path
        ]
        holder.standardInput = holderIn
        holder.standardOutput = holderOut
        try holder.run()
        var readyByte = Data()
        while !readyByte.contains(0x0A) {
            let chunk = holderOut.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            readyByte.append(chunk)
        }
        XCTAssertEqual(String(data: readyByte, encoding: .utf8), "LOCKED\n")

        XCTAssertEqual(try manager2.sweepStalePNGFiles(), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: remotePNG.path))

        try holderIn.fileHandleForWriting.close()
        holder.waitUntilExit()
        XCTAssertEqual(holder.terminationStatus, 0)

        XCTAssertEqual(try manager2.sweepStalePNGFiles(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remotePNG.path))
    }
}
