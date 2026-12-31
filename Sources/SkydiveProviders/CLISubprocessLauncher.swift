import Darwin
import Foundation
import SkydiveCore
import os

public enum CLISubprocessEnvironmentBuilder: Sendable {
    private static let allowedBaseKeys = ["PATH", "HOME", "USER", "LANG", "TMPDIR"]

    public static func build(
        for kind: CLIRuntimeKind,
        isolatedRuntimeDirectory: URL,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in allowedBaseKeys {
            if let value = hostEnvironment[key], !value.isEmpty {
                env[key] = value
            }
        }
        if env["PATH"] == nil { env["PATH"] = "/usr/bin:/bin" }
        env["NO_COLOR"] = "1"
        env[kind.environmentDirectoryVariableName] = isolatedRuntimeDirectory.path
        return env
    }
}

public struct CLISubprocessLaunchConfiguration: Sendable, Equatable {
    public let executablePath: String
    public let arguments: [String]
    public let workingDirectoryURL: URL
    public let environment: [String: String]

    public init(executablePath: String, arguments: [String], workingDirectoryURL: URL, environment: [String: String]) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.workingDirectoryURL = workingDirectoryURL
        self.environment = environment
    }
}

public protocol CLILineSubprocess: Sendable {
    var stdoutLines: AsyncStream<String> { get }
    var isRunning: Bool { get }
    var processIdentifier: pid_t? { get }
    func nextLine() async -> String?
    func writeLine(_ line: String) async throws
    func closeStdin() async
    func stderrSnapshot() -> String
    func waitForExit() async -> Int32
    func terminate(graceSeconds: TimeInterval) async
    func killImmediately() async
}

public extension CLILineSubprocess {
    var processIdentifier: pid_t? { nil }

    func nextLine() async -> String? {
        await withTaskCancellationHandler {
            var iterator = stdoutLines.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            Task.detached { [self] in
                await self.terminate(graceSeconds: 0.25)
            }
        }
    }

    func terminate() async { await terminate(graceSeconds: 1.5) }

    func killImmediately() async { await terminate(graceSeconds: 0.0) }
}

public protocol CLISubprocessLaunching: Sendable {
    func launch(_ configuration: CLISubprocessLaunchConfiguration) throws -> any CLILineSubprocess
}

public struct FoundationCLISubprocessLauncher: CLISubprocessLaunching, Sendable {
    public let writeTimeoutSeconds: TimeInterval
    public let waitForExitTimeoutSeconds: TimeInterval

    public init(writeTimeoutSeconds: TimeInterval = 5.0, waitForExitTimeoutSeconds: TimeInterval = 5.0) {
        self.writeTimeoutSeconds = max(0.05, writeTimeoutSeconds)
        self.waitForExitTimeoutSeconds = max(0.05, waitForExitTimeoutSeconds)
    }

    public func launch(_ configuration: CLISubprocessLaunchConfiguration) throws -> any CLILineSubprocess {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: configuration.executablePath)
        process.arguments = configuration.arguments
        process.currentDirectoryURL = configuration.workingDirectoryURL
        process.environment = configuration.environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let handle = FoundationCLILineSubprocess(
            process: process,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe,
            writeTimeoutSeconds: writeTimeoutSeconds,
            waitForExitTimeoutSeconds: waitForExitTimeoutSeconds
        )
        do {
            try process.run()
        } catch {
            handle.cleanupPipesAfterLaunchFailure()
            throw CLISubprocessError.launchFailed(String(describing: error))
        }
        handle.startReadersAfterLaunch()
        return handle
    }
}

private final class FoundationCLILineSubprocess: CLILineSubprocess, @unchecked Sendable {
    private static let maxStderrBytes = 16_384
    private static let readChunkSize = 8_192

    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let writeTimeoutSeconds: TimeInterval
    private let waitForExitTimeoutSeconds: TimeInterval
    private let ioQueue: DispatchQueue
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    private var stdoutPending = Data()
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?

    private struct State {
        var stdinClosed = false
        var boundedExitWaiters: [UUID: CheckedContinuation<Int32?, Never>] = [:]
        var cancelledExitWaiterIDs: Set<UUID> = []
        var exitCode: Int32? = nil
        var stderrBuffer = Data()
        var lineBuffer: [String] = []
        var lineWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
        var cancelledWaiterIDs: Set<UUID> = []
        var stdoutFinished = false
        var stdoutSourceCancelled = false
        var stderrSourceCancelled = false
    }

    init(
        process: Process,
        stdinPipe: Pipe,
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        writeTimeoutSeconds: TimeInterval,
        waitForExitTimeoutSeconds: TimeInterval
    ) {
        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.writeTimeoutSeconds = writeTimeoutSeconds
        self.waitForExitTimeoutSeconds = waitForExitTimeoutSeconds
        self.ioQueue = DispatchQueue(label: "app.skydive.cli-subprocess.\(UUID().uuidString.lowercased())")

        process.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            let status = terminated.terminationStatus
            let boundedWaiters = self.stateLock.withLock { state -> [CheckedContinuation<Int32?, Never>] in
                state.exitCode = status
                let bounded = Array(state.boundedExitWaiters.values)
                state.boundedExitWaiters.removeAll()
                return bounded
            }
            for waiter in boundedWaiters { waiter.resume(returning: status) }
        }
    }

    deinit {
        finishStdoutLines()
        stdoutSource?.cancel()
        stdoutSource = nil
        stderrSource?.cancel()
        stderrSource = nil
    }

    var stdoutLines: AsyncStream<String> {
        AsyncStream<String> { [weak self] in
            guard let self else { return nil }
            return await self.nextLine()
        }
    }

    var isRunning: Bool {
        stateLock.withLock { $0.exitCode == nil } && process.isRunning
    }

    var processIdentifier: pid_t? {
        let pid = process.processIdentifier
        return pid > 0 ? pid : nil
    }

    func startReadersAfterLaunch() {
        let stdinFD = stdinPipe.fileHandleForWriting.fileDescriptor
        setNonBlocking(stdinFD)
        _ = Darwin.fcntl(stdinFD, F_SETNOSIGPIPE, 1)
        startStdoutReader()
        startStderrReader()
    }

    func nextLine() async -> String? {
        if Task.isCancelled {
            handleCancellationTearDown()
            return nil
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enum Action {
                    case immediate(String?)
                    case suspended
                }
                let action = stateLock.withLock { state -> Action in
                    if state.cancelledWaiterIDs.remove(waiterID) != nil {
                        return .immediate(nil)
                    }
                    if !state.lineBuffer.isEmpty {
                        return .immediate(state.lineBuffer.removeFirst())
                    }
                    if state.stdoutFinished {
                        return .immediate(nil)
                    }
                    state.lineWaiters[waiterID] = continuation
                    return .suspended
                }
                if case .immediate(let value) = action {
                    continuation.resume(returning: value)
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let waiter = self.stateLock.withLock { state -> CheckedContinuation<String?, Never>? in
                if let pending = state.lineWaiters.removeValue(forKey: waiterID) {
                    return pending
                }
                state.cancelledWaiterIDs.insert(waiterID)
                return nil
            }
            waiter?.resume(returning: nil)
            self.handleCancellationTearDown()
        }
    }

    func writeLine(_ line: String) async throws {
        if Task.isCancelled {
            handleCancellationTearDown()
            throw CancellationError()
        }
        guard let data = (line + "\n").data(using: .utf8) else {
            throw CLISubprocessError.ioFailure("Failed to encode stdin line as UTF-8.")
        }
        let bytes = Array(data)
        let deadline = ContinuousClock.now + .milliseconds(max(1, Int((writeTimeoutSeconds * 1000.0).rounded())))
        var offset = 0
        while offset < bytes.count {
            if Task.isCancelled {
                handleCancellationTearDown()
                throw CancellationError()
            }
            enum WriteStep { case wrote(Int), retry, closed, err(Int32) }
            let currentOffset = offset
            let step = stateLock.withLock { state -> WriteStep in
                if state.stdinClosed { return .closed }
                let fd = stdinPipe.fileHandleForWriting.fileDescriptor
                guard fd >= 0 else { return .closed }
                let n = bytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.write(fd, base.advanced(by: currentOffset), bytes.count - currentOffset)
                }
                if n > 0 { return .wrote(n) }
                let code = Darwin.errno
                if code == EINTR { return .wrote(0) }
                if code == EAGAIN || code == EWOULDBLOCK { return .retry }
                if code == EPIPE || code == EBADF { return .closed }
                return .err(code)
            }
            switch step {
            case .wrote(let n):
                offset += n
            case .retry:
                if ContinuousClock.now >= deadline {
                    await terminate(graceSeconds: 0.25)
                    throw CLISubprocessError.ioFailure("Timed out writing to CLI subprocess stdin.")
                }
                if !isRunning {
                    closeStdinSync()
                    throw CLISubprocessError.processClosed
                }
                do { try await Task.sleep(for: .milliseconds(10)) } catch {
                    handleCancellationTearDown()
                    throw error
                }
            case .closed:
                closeStdinSync()
                throw CLISubprocessError.processClosed
            case .err(let code):
                closeStdinSync()
                throw CLISubprocessError.ioFailure("write failed (errno \(code)).")
            }
        }
    }

    func closeStdin() async {
        closeStdinSync()
    }

    func stderrSnapshot() -> String {
        stateLock.withLock { String(data: $0.stderrBuffer, encoding: .utf8) ?? "" }
    }

    func waitForExit() async -> Int32 {
        if let code = stateLock.withLock({ $0.exitCode }) { return code }
        if Task.isCancelled {
            await terminate(graceSeconds: 0.25)
            return stateLock.withLock { $0.exitCode } ?? -1
        }
        let timeoutMs = max(1, Int((waitForExitTimeoutSeconds * 1000.0).rounded()))
        if let code = await waitForExitBounded(milliseconds: timeoutMs, cancellable: true) {
            return code
        }
        await terminate(graceSeconds: 0.25)
        return stateLock.withLock { $0.exitCode } ?? -1
    }

    func terminate(graceSeconds: TimeInterval) async {
        closeStdinSync()
        if let pid = processIdentifier, isRunning {
            process.terminate()
            let waitMs = Int((max(0.0, graceSeconds) * 1000.0).rounded())
            if waitMs > 0 && isRunning {
                _ = await waitForExitBounded(milliseconds: waitMs)
            }
            if isRunning {
                _ = Darwin.kill(pid, SIGKILL)
                _ = await waitForExitBounded(milliseconds: 250)
            }
        }
        finishAndCancelSources()
    }

    func killImmediately() async {
        closeStdinSync()
        finishAndCancelSources()
        if let pid = processIdentifier, isRunning {
            _ = Darwin.kill(pid, SIGKILL)
            _ = await waitForExitBounded(milliseconds: 250)
        }
    }

    fileprivate func cleanupPipesAfterLaunchFailure() {
        finishStdoutLines()
        closeStdinSync()
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
    }

    private func closeStdinSync() {
        stateLock.withLock { state in
            if state.stdinClosed { return }
            state.stdinClosed = true
            try? stdinPipe.fileHandleForWriting.close()
        }
    }

    private func handleCancellationTearDown() {
        closeStdinSync()
        finishAndCancelSources()
        guard let pid = processIdentifier, isRunning else { return }
        _ = Darwin.kill(pid, SIGTERM)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(250)) {
            guard self.isRunning else { return }
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    private func waitForExitBounded(milliseconds: Int, cancellable: Bool = false) async -> Int32? {
        let waiterID = UUID()
        let body: () async -> Int32? = { [weak self] in
            await withCheckedContinuation { continuation in
                guard let self else { continuation.resume(returning: nil); return }
                let immediate: (Bool, Int32?) = self.stateLock.withLock { state in
                    if cancellable && state.cancelledExitWaiterIDs.remove(waiterID) != nil { return (true, nil) }
                    if let code = state.exitCode { return (true, code) }
                    state.boundedExitWaiters[waiterID] = continuation
                    return (false, nil)
                }
                if immediate.0 { continuation.resume(returning: immediate.1); return }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(max(1, milliseconds))) { [weak self] in
                    let waiter = self?.stateLock.withLock { $0.boundedExitWaiters.removeValue(forKey: waiterID) }
                    waiter?.resume(returning: nil)
                }
            }
        }
        guard cancellable else { return await body() }
        return await withTaskCancellationHandler { await body() } onCancel: { [weak self] in
            guard let self else { return }
            let waiter = self.stateLock.withLock { state -> CheckedContinuation<Int32?, Never>? in
                if let pending = state.boundedExitWaiters.removeValue(forKey: waiterID) { return pending }
                state.cancelledExitWaiterIDs.insert(waiterID)
                return nil
            }
            waiter?.resume(returning: nil)
        }
    }

    private func enqueueStdoutLine(_ line: String) {
        let waiter = stateLock.withLock { state -> CheckedContinuation<String?, Never>? in
            guard !state.stdoutFinished else { return nil }
            if let firstKey = state.lineWaiters.keys.first, let w = state.lineWaiters.removeValue(forKey: firstKey) {
                return w
            }
            state.lineBuffer.append(line)
            return nil
        }
        waiter?.resume(returning: line)
    }

    private func finishStdoutLines() {
        let waiters = stateLock.withLock { state -> [CheckedContinuation<String?, Never>] in
            state.stdoutFinished = true
            let pending = Array(state.lineWaiters.values)
            state.lineWaiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    private func finishAndCancelSources() {
        finishStdoutLines()
        ioQueue.async { [weak self] in
            guard let self else { return }
            let (cancelOut, cancelErr) = self.stateLock.withLock { state -> (Bool, Bool) in
                let out = !state.stdoutSourceCancelled
                let err = !state.stderrSourceCancelled
                state.stdoutSourceCancelled = true
                state.stderrSourceCancelled = true
                return (out, err)
            }
            if cancelOut, let src = self.stdoutSource {
                self.stdoutSource = nil
                src.cancel()
            }
            if cancelErr, let src = self.stderrSource {
                self.stderrSource = nil
                src.cancel()
            }
        }
    }

    private func setNonBlocking(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private func startStdoutReader() {
        let handle = stdoutPipe.fileHandleForReading
        let fd = handle.fileDescriptor
        setNonBlocking(fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainStdout(fd: fd)
        }
        source.setCancelHandler {
            try? handle.close()
        }
        stdoutSource = source
        source.resume()
    }

    private func drainStdout(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: Self.readChunkSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if n > 0 {
                stdoutPending.append(contentsOf: buffer[0..<n])
                while let idx = stdoutPending.firstIndex(of: 0x0A) {
                    var lineData = Data(stdoutPending[..<idx])
                    stdoutPending.removeSubrange(...idx)
                    if lineData.last == 0x0D { lineData.removeLast() }
                    if let line = String(data: lineData, encoding: .utf8) {
                        enqueueStdoutLine(line)
                    }
                }
            } else if n == 0 {
                if !stdoutPending.isEmpty {
                    var lineData = stdoutPending
                    stdoutPending.removeAll()
                    if lineData.last == 0x0D { lineData.removeLast() }
                    if let line = String(data: lineData, encoding: .utf8) {
                        enqueueStdoutLine(line)
                    }
                }
                finishStdoutLines()
                cancelStdoutSourceOnQueue()
                return
            } else {
                let err = Darwin.errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { return }
                finishStdoutLines()
                cancelStdoutSourceOnQueue()
                return
            }
        }
    }

    private func cancelStdoutSourceOnQueue() {
        let shouldCancel = stateLock.withLock { state -> Bool in
            if state.stdoutSourceCancelled { return false }
            state.stdoutSourceCancelled = true
            return true
        }
        if shouldCancel, let src = stdoutSource {
            stdoutSource = nil
            src.cancel()
        }
    }

    private func startStderrReader() {
        let handle = stderrPipe.fileHandleForReading
        let fd = handle.fileDescriptor
        setNonBlocking(fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainStderr(fd: fd)
        }
        source.setCancelHandler {
            try? handle.close()
        }
        stderrSource = source
        source.resume()
    }

    private func drainStderr(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: Self.readChunkSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if n > 0 {
                let chunk = buffer[0..<n]
                stateLock.withLock { state in
                    if state.stderrBuffer.count < Self.maxStderrBytes {
                        let remaining = Self.maxStderrBytes - state.stderrBuffer.count
                        state.stderrBuffer.append(contentsOf: chunk.prefix(remaining))
                    }
                }
            } else if n == 0 {
                cancelStderrSourceOnQueue()
                return
            } else {
                let err = Darwin.errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { return }
                cancelStderrSourceOnQueue()
                return
            }
        }
    }

    private func cancelStderrSourceOnQueue() {
        let shouldCancel = stateLock.withLock { state -> Bool in
            if state.stderrSourceCancelled { return false }
            state.stderrSourceCancelled = true
            return true
        }
        if shouldCancel, let src = stderrSource {
            stderrSource = nil
            src.cancel()
        }
    }
}
