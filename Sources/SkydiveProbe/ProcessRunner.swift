import Foundation

struct ProcessCaptureResult: Sendable {
    var executablePath: String
    var arguments: [String]
    var exitCode: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    var launchError: String?

    var combinedTrimmedOutput: String {
        if let launchError {
            return "launch_error: \(launchError)"
        }
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty && !err.isEmpty {
            return "\(out)\n\(err)"
        }
        if !out.isEmpty {
            return out
        }
        if !err.isEmpty {
            return err
        }
        return timedOut ? "timed_out" : ""
    }
}

enum ProbeTiming {
    static func elapsedMs(since start: ContinuousClock.Instant, to end: ContinuousClock.Instant = .now) -> Double {
        let duration = start.duration(to: end)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds)
        return roundTo3((seconds * 1_000.0) + (attoseconds / 1_000_000_000_000_000.0))
    }

    static func roundTo3(_ value: Double) -> Double {
        (value * 1_000.0).rounded() / 1_000.0
    }

    static func roundTo4(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }

    static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        if sorted.count == 1 { return roundTo3(sorted[0]) }
        let clamped = min(max(p, 0.0), 1.0)
        let position = clamped * Double(sorted.count - 1)
        let lowerIndex = Int(position.rounded(.down))
        let upperIndex = Int(position.rounded(.up))
        if lowerIndex == upperIndex {
            return roundTo3(sorted[lowerIndex])
        }
        let weight = position - Double(lowerIndex)
        let interpolated = sorted[lowerIndex] * (1.0 - weight) + sorted[upperIndex] * weight
        return roundTo3(interpolated)
    }
}

enum ProcessRunner {
    static func run(
        executablePath: String,
        arguments: [String] = [],
        timeoutSeconds: Double = 15.0
    ) async -> ProcessCaptureResult {
        await Task.detached(priority: .userInitiated) {
            runSynchronously(
                executablePath: executablePath,
                arguments: arguments,
                timeoutSeconds: timeoutSeconds
            )
        }.value
    }

    private static func runSynchronously(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: Double
    ) -> ProcessCaptureResult {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: executablePath) else {
            return ProcessCaptureResult(
                executablePath: executablePath,
                arguments: arguments,
                exitCode: -1,
                stdout: "",
                stderr: "",
                timedOut: false,
                launchError: "Executable not found or not executable at \(executablePath)"
            )
        }

        let runID = UUID().uuidString
        let tempDir = fm.temporaryDirectory.appendingPathComponent("skydive-proc-\(runID)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return ProcessCaptureResult(
                executablePath: executablePath,
                arguments: arguments,
                exitCode: -1,
                stdout: "",
                stderr: "",
                timedOut: false,
                launchError: "Failed to create scratch dir: \(error.localizedDescription)"
            )
        }
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let stdoutURL = tempDir.appendingPathComponent("stdout.txt")
        let stderrURL = tempDir.appendingPathComponent("stderr.txt")
        _ = fm.createFile(atPath: stdoutURL.path, contents: nil)
        _ = fm.createFile(atPath: stderrURL.path, contents: nil)

        guard let stdoutHandle = try? FileHandle(forWritingTo: stdoutURL),
              let stderrHandle = try? FileHandle(forWritingTo: stderrURL) else {
            return ProcessCaptureResult(
                executablePath: executablePath,
                arguments: arguments,
                exitCode: -1,
                stdout: "",
                stderr: "",
                timedOut: false,
                launchError: "Failed to open temporary output handles"
            )
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle

        do {
            try process.run()
        } catch {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            return ProcessCaptureResult(
                executablePath: executablePath,
                arguments: arguments,
                exitCode: -1,
                stdout: "",
                stderr: "",
                timedOut: false,
                launchError: error.localizedDescription
            )
        }

        let start = ContinuousClock.now
        var timedOut = false
        let timeoutMs = max(100.0, timeoutSeconds * 1_000.0)

        while process.isRunning {
            if ProbeTiming.elapsedMs(since: start) >= timeoutMs {
                timedOut = true
                process.terminate()
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        process.waitUntilExit()
        try? stdoutHandle.close()
        try? stderrHandle.close()

        let stdoutData = (try? Data(contentsOf: stdoutURL)) ?? Data()
        let stderrData = (try? Data(contentsOf: stderrURL)) ?? Data()

        return ProcessCaptureResult(
            executablePath: executablePath,
            arguments: arguments,
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self),
            timedOut: timedOut,
            launchError: nil
        )
    }
}
