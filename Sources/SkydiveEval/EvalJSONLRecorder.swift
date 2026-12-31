import Darwin
import Foundation
import SkydiveCore

@_silgen_name("flock")
private func skydiveFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum EvalJSONLRecorderError: Error, LocalizedError, Sendable, Equatable {
    case invalidTargetDirectory(reason: String)
    case directoryCreationFailed(reason: String, errnoCode: Int32?)
    case openFailed(fileName: String, errnoCode: Int32, reason: String)
    case lockFailed(fileName: String, errnoCode: Int32)
    case writeFailed(fileName: String, errnoCode: Int32, reason: String)
    case encodingProducedInvalidLine(reason: String)
    case malformedJSONLLine(lineNumber: Int, reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidTargetDirectory(let reason):
            return "Invalid eval JSONL target directory: \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .directoryCreationFailed(let reason, let errnoCode):
            let suffix = errnoCode.map { " (errno \($0))" } ?? ""
            return "Failed to create eval JSONL directory: \(ScratchWorkspace.sanitizeArtifactString(reason))\(suffix)"
        case .openFailed(let fileName, let errnoCode, let reason):
            return "Failed to open \(fileName) (errno \(errnoCode)): \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .lockFailed(let fileName, let errnoCode):
            return "Failed to acquire file lock on \(fileName) (errno \(errnoCode))"
        case .writeFailed(let fileName, let errnoCode, let reason):
            return "Failed to append to \(fileName) (errno \(errnoCode)): \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .encodingProducedInvalidLine(let reason):
            return "Invalid JSONL serialization for EvalRunRecord: \(reason)"
        case .malformedJSONLLine(let lineNumber, let reason):
            return "Malformed JSONL record on line \(lineNumber): \(reason)"
        }
    }
}

/// Thread-safe JSONL writer for `DESIGN.md` §8.3 23-key nullable `EvalRunRecord` entries,
/// writing `<eval-dir>/runs-<YYYYMMDD>.jsonl` (or an explicit `.jsonl` file URL for CLI gates).
public actor EvalJSONLRecorder: EvalRecording {
    private enum TargetLocation: Sendable {
        case datedDirectory(URL, TimeZone, @Sendable () -> Date)
        case explicitFile(URL)
    }

    public nonisolated let directoryURL: URL

    private let target: TargetLocation
    private var enabled: Bool
    private let encoder: JSONEncoder

    public init(
        directoryURL: URL = EvalJSONLRecorder.defaultDirectoryURL(),
        isEnabled: Bool = false,
        timeZone: TimeZone = .current,
        dateProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let standardizedDir = directoryURL.standardizedFileURL
        self.directoryURL = standardizedDir
        self.target = .datedDirectory(standardizedDir, timeZone, dateProvider)
        self.enabled = isEnabled

        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = jsonEncoder
    }

    public init(
        explicitFileURL: URL,
        isEnabled: Bool = true
    ) {
        let standardizedFile = explicitFileURL.standardizedFileURL
        self.directoryURL = standardizedFile.deletingLastPathComponent()
        self.target = .explicitFile(standardizedFile)
        self.enabled = isEnabled

        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = jsonEncoder
    }

    public static func defaultDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-eval-logs", isDirectory: true)
            .standardizedFileURL
    }

    public static func runsFileName(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "runs-%04d%02d%02d.jsonl", year, month, day)
    }

    public func setEnabled(_ enabled: Bool) async {
        self.enabled = enabled
    }

    public func isEnabled() async -> Bool {
        enabled
    }

    public func activeFileURL() -> URL {
        switch target {
        case .datedDirectory(let baseDir, let timeZone, let dateProvider):
            let fileName = Self.runsFileName(for: dateProvider(), timeZone: timeZone)
            return baseDir.appendingPathComponent(fileName, isDirectory: false)
        case .explicitFile(let fileURL):
            return fileURL
        }
    }

    public func record(_ entry: EvalRunRecord) async throws {
        guard enabled else {
            return
        }

        let fileURL = activeFileURL()
        guard fileURL.isFileURL else {
            throw EvalJSONLRecorderError.invalidTargetDirectory(reason: "Target URL must be a file URL")
        }

        let encodedLine = try Self.encodeSingleLineJSONL(entry, using: encoder)
        try Self.ensureParentDirectoryExists(fileURL.deletingLastPathComponent())
        try Self.appendAtomically(encodedLine, to: fileURL)
    }

    public func readCurrentRecords() throws -> [EvalRunRecord] {
        let fileURL = activeFileURL()
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        return try Self.readRecords(from: fileURL)
    }

    public static func readRecords(from fileURL: URL) throws -> [EvalRunRecord] {
        let rawData = try Data(contentsOf: fileURL)
        guard !rawData.isEmpty else {
            return []
        }
        guard let content = String(data: rawData, encoding: .utf8) else {
            throw EvalJSONLRecorderError.malformedJSONLLine(
                lineNumber: 1,
                reason: "File is not valid UTF-8"
            )
        }

        let decoder = JSONDecoder()
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        var records: [EvalRunRecord] = []

        for (zeroBasedIndex, rawLine) in lines.enumerated() {
            // Allow a single trailing empty slice produced by the final `\n` terminator.
            if rawLine.isEmpty && zeroBasedIndex == lines.count - 1 {
                continue
            }
            let lineNumber = zeroBasedIndex + 1
            let trimmed = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !trimmed.isEmpty else {
                throw EvalJSONLRecorderError.malformedJSONLLine(
                    lineNumber: lineNumber,
                    reason: "Unexpected blank line inside JSONL stream"
                )
            }
            let lineData = Data(trimmed.utf8)
            do {
                let decoded = try decoder.decode(EvalRunRecord.self, from: lineData)
                records.append(decoded)
            } catch {
                throw EvalJSONLRecorderError.malformedJSONLLine(
                    lineNumber: lineNumber,
                    reason: error.localizedDescription
                )
            }
        }

        return records
    }

    // MARK: - Private Helpers

    private static func encodeSingleLineJSONL(
        _ entry: EvalRunRecord,
        using encoder: JSONEncoder
    ) throws -> Data {
        var data = try encoder.encode(entry)
        if data.contains(0x0A) || data.contains(0x0D) {
            throw EvalJSONLRecorderError.encodingProducedInvalidLine(
                reason: "Encoded JSON contained an unescaped newline byte"
            )
        }

        // Verify all 23 canonical §8.3 keys (including explicit JSON nulls) are present.
        guard let jsonObject = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              jsonObject.count == EvalRunRecord.canonicalFieldNames.count else {
            throw EvalJSONLRecorderError.encodingProducedInvalidLine(
                reason: "Encoded JSON did not contain all 23 canonical §8.3 keys"
            )
        }

        data.append(0x0A)
        return data
    }

    private static func ensureParentDirectoryExists(_ parentURL: URL) throws {
        let path = parentURL.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw EvalJSONLRecorderError.invalidTargetDirectory(
                    reason: "Parent path exists and is not a directory"
                )
            }
            return
        }

        var linkStat = Darwin.stat()
        if Darwin.lstat(path, &linkStat) == 0 {
            throw EvalJSONLRecorderError.invalidTargetDirectory(
                reason: "Parent path exists as a broken symbolic link"
            )
        }

        do {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } catch {
            throw EvalJSONLRecorderError.directoryCreationFailed(
                reason: error.localizedDescription,
                errnoCode: nil
            )
        }
    }

    private static func appendAtomically(_ lineData: Data, to fileURL: URL) throws {
        let fileName = fileURL.lastPathComponent
        let openFlags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(fileURL.path, openFlags, mode_t(0o600))
        guard fd >= 0 else {
            let err = Darwin.errno
            throw EvalJSONLRecorderError.openFailed(
                fileName: fileName,
                errnoCode: err,
                reason: String(cString: Darwin.strerror(err))
            )
        }
        defer {
            _ = Darwin.close(fd)
        }

        var lockResult: Int32 = 0
        repeat {
            lockResult = skydiveFlock(fd, LOCK_EX)
        } while lockResult != 0 && Darwin.errno == EINTR

        guard lockResult == 0 else {
            throw EvalJSONLRecorderError.lockFailed(fileName: fileName, errnoCode: Darwin.errno)
        }
        defer {
            _ = skydiveFlock(fd, LOCK_UN)
        }

        try lineData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return
            }
            var totalWritten = 0
            let totalBytes = rawBuffer.count
            while totalWritten < totalBytes {
                let remaining = totalBytes - totalWritten
                let ptr = baseAddress.advanced(by: totalWritten)
                let written = Darwin.write(fd, ptr, remaining)
                if written < 0 {
                    let err = Darwin.errno
                    if err == EINTR {
                        continue
                    }
                    throw EvalJSONLRecorderError.writeFailed(
                        fileName: fileName,
                        errnoCode: err,
                        reason: String(cString: Darwin.strerror(err))
                    )
                }
                if written == 0 {
                    throw EvalJSONLRecorderError.writeFailed(
                        fileName: fileName,
                        errnoCode: EIO,
                        reason: "Zero-byte write while appending JSONL record"
                    )
                }
                totalWritten += written
            }
        }
    }
}
