import CryptoKit
import Darwin
import Foundation

public struct FileManifestEntry: Sendable, Equatable, Hashable, Codable {
    public enum EntryKind: String, Sendable, Equatable, Hashable, Codable { case regularFile, directory }
    public static let directoryDigestTag = "directory"

    public var relativePath: String
    public var canonicalPath: String
    public var kind: EntryKind
    public var inode: UInt64
    public var device: UInt64
    public var mtimeNanoseconds: Int64
    public var byteSize: UInt64
    public var sha256Hex: String

    public init(
        relativePath: String, canonicalPath: String, kind: EntryKind, inode: UInt64,
        device: UInt64, mtimeNanoseconds: Int64, byteSize: UInt64, sha256Hex: String
    ) {
        self.relativePath = relativePath; self.canonicalPath = canonicalPath; self.kind = kind
        self.inode = inode; self.device = device; self.mtimeNanoseconds = mtimeNanoseconds
        self.byteSize = byteSize; self.sha256Hex = sha256Hex
    }
}

public enum FileManifestError: Error, Sendable, Equatable {
    case missingPath(String)
    case symlinkNotAllowed(String)
    case unsupportedFileType(String)
    case concurrentModification(String)
    case unreadableFile(String, String)
    case invalidEntry(String)
}

public enum HighConsequenceFileManifest {
    private static let manifestChunkBytes = 65_536
    private static let maxDirectoryDepth = 128
    private static let sipRootAliases: Set<String> = ["var", "tmp", "etc"]

    private static func compareUTF8(_ lhs: String, _ rhs: String) -> Int {
        let a = lhs.utf8, b = rhs.utf8
        if a.elementsEqual(b) { return 0 }
        return a.lexicographicallyPrecedes(b) ? -1 : 1
    }

    @discardableResult
    static func recordAncestorKey(_ canonicalPath: String, into seenKeys: inout Set<[UInt8]>) -> Bool {
        seenKeys.insert(Array(canonicalPath.utf8)).inserted
    }

    public static func sortedEntries(_ entries: [FileManifestEntry]) -> [FileManifestEntry] {
        entries.sorted {
            let cCmp = compareUTF8($0.canonicalPath, $1.canonicalPath); if cCmp != 0 { return cCmp < 0 }
            let rCmp = compareUTF8($0.relativePath, $1.relativePath); if rCmp != 0 { return rCmp < 0 }
            if $0.kind.rawValue != $1.kind.rawValue { return $0.kind.rawValue < $1.kind.rawValue }
            if $0.device != $1.device { return $0.device < $1.device }
            if $0.inode != $1.inode { return $0.inode < $1.inode }
            if $0.mtimeNanoseconds != $1.mtimeNanoseconds { return $0.mtimeNanoseconds < $1.mtimeNanoseconds }
            if $0.byteSize != $1.byteSize { return $0.byteSize < $1.byteSize }
            return compareUTF8($0.sha256Hex, $1.sha256Hex) < 0
        }
    }

    public static func validateEntry(_ entry: FileManifestEntry) throws {
        guard isValidRelativePath(entry.relativePath) else {
            throw FileManifestError.invalidEntry("Invalid relativePath: '\(entry.relativePath)'")
        }
        guard isValidCanonicalPath(entry.canonicalPath) else {
            throw FileManifestError.invalidEntry("Invalid canonicalPath: '\(entry.canonicalPath)'")
        }
        guard entry.inode != 0 else {
            throw FileManifestError.invalidEntry("Zero inode for '\(entry.canonicalPath)'")
        }
        switch entry.kind {
        case .regularFile:
            guard isValidLowercaseSHA256Hex(entry.sha256Hex) else {
                throw FileManifestError.invalidEntry("Invalid sha256Hex for '\(entry.canonicalPath)'")
            }
        case .directory:
            guard entry.sha256Hex == FileManifestEntry.directoryDigestTag, entry.byteSize == 0 else {
                throw FileManifestError.invalidEntry("Invalid directory metadata for '\(entry.canonicalPath)'")
            }
        }
    }

    public static func digestHex(of entries: [FileManifestEntry]) throws -> String? {
        guard !entries.isEmpty else { return nil }
        let sorted = sortedEntries(entries)
        var hasher = SHA256()
        updateLengthPrefixed(&hasher, string: "\(sorted.count)")
        for (idx, e) in sorted.enumerated() {
            try validateEntry(e)
            if idx > 0 && sorted[idx - 1].canonicalPath.utf8.elementsEqual(e.canonicalPath.utf8) {
                throw FileManifestError.invalidEntry("Duplicate canonicalPath: '\(e.canonicalPath)'")
            }
            for field in [e.relativePath, e.canonicalPath, e.kind.rawValue, "\(e.device)", "\(e.inode)", "\(e.mtimeNanoseconds)", "\(e.byteSize)", e.sha256Hex] {
                updateLengthPrefixed(&hasher, string: field)
            }
        }
        return hexString(from: hasher.finalize())
    }

    public static func computeSHA256Hex(entries: [FileManifestEntry]) -> String? {
        try? digestHex(of: entries)
    }

    private static func isValidLowercaseSHA256Hex(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == 64 else { return false }
        return utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    private static func isValidSingleComponent(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && !bytes.contains(0x2F) && !bytes.contains(0)
            && !bytes.elementsEqual([0x2E]) && !bytes.elementsEqual([0x2E, 0x2E])
    }

    private static func isValidCanonicalPath(_ path: String) -> Bool {
        let bytes = path.utf8
        guard bytes.first == 0x2F, !bytes.contains(0) else { return false }
        let rest = bytes.dropFirst()
        return !rest.isEmpty && !rest.split(separator: 0x2F, omittingEmptySubsequences: false).contains(where: {
            $0.isEmpty || $0.elementsEqual([0x2E]) || $0.elementsEqual([0x2E, 0x2E])
        })
    }

    private static func isValidRelativePath(_ path: String) -> Bool {
        let bytes = path.utf8
        return !bytes.isEmpty && bytes.first != 0x2F && !bytes.contains(0)
            && !bytes.split(separator: 0x2F, omittingEmptySubsequences: false).contains(where: {
                $0.isEmpty || $0.elementsEqual([0x2E]) || $0.elementsEqual([0x2E, 0x2E])
            })
    }

    public static func compute(for urls: [URL]) throws -> [FileManifestEntry] {
        try compute(for: urls, onBeforePostFstat: nil)
    }

    private struct CapturedStatSnapshot {
        let canonicalPath: String
        let kind: FileManifestEntry.EntryKind
        let stat: Darwin.stat
    }

    static func compute(for urls: [URL], onBeforePostFstat: ((String) throws -> Void)?, onAfterReadChunk: ((String) throws -> Void)? = nil) throws -> [FileManifestEntry] {
        var validated: [(components: [String], leaf: String)] = []
        validated.reserveCapacity(urls.count)
        for url in urls {
            guard url.isFileURL else { throw FileManifestError.unsupportedFileType(url.absoluteString) }
            let components = try splitValidatedComponents(rawPath: url.path)
            validated.append((components: components, leaf: components[components.count - 1]))
        }
        let baseCounts = Dictionary(grouping: validated.map(\.leaf), by: { $0 }).mapValues(\.count)
        var entries: [FileManifestEntry] = []
        var snapshots: [CapturedStatSnapshot] = []
        var seenAncestorPaths = Set<[UInt8]>()
        for item in validated {
            let useFullLabel = (baseCounts[item.leaf] ?? 0) > 1
            entries.append(contentsOf: try captureRoot(
                components: item.components, defaultRootLabel: item.leaf,
                useCanonicalAsRootLabel: useFullLabel, onBeforePostFstat: onBeforePostFstat,
                onAfterReadChunk: onAfterReadChunk, snapshots: &snapshots,
                seenAncestorPaths: &seenAncestorPaths
            ))
        }
        try verifySnapshotsUnchanged(snapshots)
        let sorted = sortedEntries(entries)
        var deduped: [FileManifestEntry] = []
        deduped.reserveCapacity(sorted.count)
        for e in sorted {
            if let prev = deduped.last, prev.canonicalPath.utf8.elementsEqual(e.canonicalPath.utf8) {
                guard prev.kind == e.kind, prev.device == e.device, prev.inode == e.inode,
                      prev.mtimeNanoseconds == e.mtimeNanoseconds, prev.byteSize == e.byteSize,
                      prev.sha256Hex.utf8.elementsEqual(e.sha256Hex.utf8) else {
                    throw FileManifestError.concurrentModification(e.canonicalPath)
                }
                continue
            }
            deduped.append(e)
        }
        return deduped
    }

    static func updateLengthPrefixed(_ hasher: inout SHA256, string: String) {
        let bytes = Array(string.utf8)
        hasher.update(data: Array("\(bytes.count):".utf8))
        hasher.update(data: bytes)
        hasher.update(data: [0x0A])
    }

    static func hexString(from digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func splitValidatedComponents(rawPath: String) throws -> [String] {
        let bytes = rawPath.utf8
        guard bytes.first == 0x2F, !bytes.contains(0) else { throw FileManifestError.unsupportedFileType(rawPath) }
        var components: [String] = []
        for slice in bytes.split(separator: 0x2F, omittingEmptySubsequences: true) {
            if slice.elementsEqual([0x2E, 0x2E]) { throw FileManifestError.unsupportedFileType(rawPath) }
            if !slice.elementsEqual([0x2E]) { components.append(String(decoding: slice, as: UTF8.self)) }
        }
        guard !components.isEmpty else { throw FileManifestError.unsupportedFileType(rawPath) }
        return components
    }

    private static func captureRoot(
        components initialComponents: [String], defaultRootLabel: String,
        useCanonicalAsRootLabel: Bool, onBeforePostFstat: ((String) throws -> Void)?,
        onAfterReadChunk: ((String) throws -> Void)? = nil,
        snapshots: inout [CapturedStatSnapshot],
        seenAncestorPaths: inout Set<[UInt8]>
    ) throws -> [FileManifestEntry] {
        struct AncestorStep { let parentFD: Int32; let dirFD: Int32; let component: String; let path: String; let openedStat: Darwin.stat }
        let rootFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { throw posixOpenError(path: "/", err: errno) }
        var openedFDs: [Int32] = [rootFD]
        defer { for fd in openedFDs.reversed() { Darwin.close(fd) } }
        var components = initialComponents
        if sipRootAliases.contains(components[0]),
           let target = readLinkAt(dirFD: rootFD, name: components[0]),
           target.utf8.elementsEqual("private/\(components[0])".utf8) {
            components.replaceSubrange(0...0, with: ["private", components[0]])
        }

        var currentFD = rootFD
        var currentPath = ""
        var ancestors: [AncestorStep] = []
        for idx in 0..<(components.count - 1) {
            let comp = components[idx]
            currentPath += "/\(comp)"
            guard isValidSingleComponent(comp) else { throw FileManifestError.unsupportedFileType(currentPath) }
            let nextFD = Darwin.openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                throw mapDirectoryStepError(parentFD: currentFD, name: comp, path: currentPath, err: errno)
            }
            openedFDs.append(nextFD)
            var stepStat = Darwin.stat()
            guard Darwin.fstat(nextFD, &stepStat) == 0 else { throw posixOpenError(path: currentPath, err: errno) }
            ancestors.append(AncestorStep(parentFD: currentFD, dirFD: nextFD, component: comp, path: currentPath, openedStat: stepStat))
            if recordAncestorKey(currentPath, into: &seenAncestorPaths) {
                snapshots.append(CapturedStatSnapshot(canonicalPath: currentPath, kind: .directory, stat: stepStat))
            }
            currentFD = nextFD
        }

        let leafName = components[components.count - 1]
        var entries: [FileManifestEntry] = []
        try walkOpenedLeaf(
            parentFD: currentFD, entryName: leafName, walkedPath: "\(currentPath)/\(leafName)",
            relativePath: useCanonicalAsRootLabel ? "" : defaultRootLabel,
            useCanonicalForRoot: useCanonicalAsRootLabel, onBeforePostFstat: onBeforePostFstat,
            onAfterReadChunk: onAfterReadChunk, into: &entries, snapshots: &snapshots
        )
        for step in ancestors.reversed() {
            try onBeforePostFstat?(step.path)
            var postFDStat = Darwin.stat(), afterEntryStat = Darwin.stat()
            guard Darwin.fstat(step.dirFD, &postFDStat) == 0,
                  Darwin.fstatat(step.parentFD, step.component, &afterEntryStat, AT_SYMLINK_NOFOLLOW) == 0,
                  matchesDirectoryIdentity(step.openedStat, postFDStat),
                  matchesDirectoryStat(step.openedStat, postFDStat),
                  matchesDirectoryIdentity(step.openedStat, afterEntryStat),
                  matchesDirectoryStat(step.openedStat, afterEntryStat) else {
                throw FileManifestError.concurrentModification(step.path)
            }
        }
        return entries
    }

    private static func walkOpenedLeaf(
        parentFD: Int32, entryName: String, walkedPath: String, relativePath: String,
        useCanonicalForRoot: Bool, depth: Int = 0, onBeforePostFstat: ((String) throws -> Void)?,
        onAfterReadChunk: ((String) throws -> Void)? = nil,
        into entries: inout [FileManifestEntry], snapshots: inout [CapturedStatSnapshot]
    ) throws {
        guard isValidSingleComponent(entryName) else { throw FileManifestError.unsupportedFileType(walkedPath) }
        let leafFD = Darwin.openat(parentFD, entryName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if leafFD < 0 { throw mapLeafOpenError(parentFD: parentFD, name: entryName, path: walkedPath, err: errno) }
        defer { Darwin.close(leafFD) }

        var preStat = Darwin.stat()
        guard Darwin.fstat(leafFD, &preStat) == 0 else { throw posixOpenError(path: walkedPath, err: errno) }
        let canonicalPath = canonicalPathForFD(leafFD) ?? walkedPath
        let effectiveRelative = useCanonicalForRoot
            ? (canonicalPath.utf8.first == 0x2F ? String(decoding: canonicalPath.utf8.dropFirst(), as: UTF8.self) : canonicalPath)
            : relativePath

        switch preStat.st_mode & S_IFMT {
        case S_IFREG:
            snapshots.append(CapturedStatSnapshot(canonicalPath: canonicalPath, kind: .regularFile, stat: preStat))
            entries.append(try hashRegularFileFD(
                fileFD: leafFD, parentFD: parentFD, entryName: entryName, preStat: preStat,
                canonicalPath: canonicalPath, relativePath: effectiveRelative,
                onBeforePostFstat: onBeforePostFstat, onAfterReadChunk: onAfterReadChunk
            ))
        case S_IFDIR:
            snapshots.append(CapturedStatSnapshot(canonicalPath: canonicalPath, kind: .directory, stat: preStat))
            entries.append(FileManifestEntry(
                relativePath: effectiveRelative, canonicalPath: canonicalPath, kind: .directory,
                inode: UInt64(preStat.st_ino), device: UInt64(bitPattern: Int64(preStat.st_dev)),
                mtimeNanoseconds: mtimeNanoseconds(from: preStat), byteSize: 0,
                sha256Hex: FileManifestEntry.directoryDigestTag
            ))
            let childNames = try readSortedDirectoryEntries(dirFD: leafFD, path: canonicalPath)
            if !childNames.isEmpty && depth >= maxDirectoryDepth {
                throw FileManifestError.invalidEntry("Directory nesting exceeded \(maxDirectoryDepth) levels at '\(canonicalPath)'")
            }
            for childName in childNames {
                let childWalked = canonicalPath.utf8.elementsEqual([0x2F]) ? "/\(childName)" : "\(canonicalPath)/\(childName)"
                let childRelative = effectiveRelative.isEmpty ? childName : "\(effectiveRelative)/\(childName)"
                try walkOpenedLeaf(
                    parentFD: leafFD, entryName: childName, walkedPath: childWalked, relativePath: childRelative,
                    useCanonicalForRoot: false, depth: depth + 1, onBeforePostFstat: onBeforePostFstat,
                    onAfterReadChunk: onAfterReadChunk, into: &entries, snapshots: &snapshots
                )
            }
            try onBeforePostFstat?(canonicalPath)
            var postDirStat = Darwin.stat(), afterEntryStat = Darwin.stat()
            guard Darwin.fstat(leafFD, &postDirStat) == 0,
                  Darwin.fstatat(parentFD, entryName, &afterEntryStat, AT_SYMLINK_NOFOLLOW) == 0,
                  matchesDirectoryStat(preStat, postDirStat),
                  matchesDirectoryIdentity(preStat, afterEntryStat),
                  matchesDirectoryStat(preStat, afterEntryStat) else {
                throw FileManifestError.concurrentModification(canonicalPath)
            }
        case S_IFLNK:
            throw FileManifestError.symlinkNotAllowed(canonicalPath)
        default:
            throw FileManifestError.unsupportedFileType(canonicalPath)
        }
    }

    private static func hashRegularFileFD(
        fileFD: Int32, parentFD: Int32, entryName: String, preStat: Darwin.stat,
        canonicalPath: String, relativePath: String, onBeforePostFstat: ((String) throws -> Void)?,
        onAfterReadChunk: ((String) throws -> Void)? = nil
    ) throws -> FileManifestEntry {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: manifestChunkBytes)
        var totalBytes: UInt64 = 0

        guard preStat.st_size >= 0 else { throw FileManifestError.concurrentModification(canonicalPath) }
        let expectedSize = UInt64(preStat.st_size)

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return 0 }
                return Darwin.read(fileFD, base, rawBuffer.count)
            }
            if bytesRead > 0 {
                let chunk = UInt64(bytesRead)
                if chunk > expectedSize || totalBytes > expectedSize - chunk {
                    throw FileManifestError.concurrentModification(canonicalPath)
                }
                buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(start: $0.baseAddress, count: bytesRead)) }
                totalBytes += chunk
                try onAfterReadChunk?(canonicalPath)
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw FileManifestError.unreadableFile(canonicalPath, String(cString: strerror(errno)))
            }
        }

        try onBeforePostFstat?(canonicalPath)

        var postStat = Darwin.stat(), postEntryStat = Darwin.stat()
        guard Darwin.fstat(fileFD, &postStat) == 0,
              Darwin.fstatat(parentFD, entryName, &postEntryStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw FileManifestError.concurrentModification(canonicalPath)
        }
        guard totalBytes == expectedSize,
              matchesRegularStat(preStat, postStat),
              matchesRegularStat(preStat, postEntryStat) else {
            throw FileManifestError.concurrentModification(canonicalPath)
        }

        return FileManifestEntry(
            relativePath: relativePath, canonicalPath: canonicalPath, kind: .regularFile,
            inode: UInt64(preStat.st_ino), device: UInt64(bitPattern: Int64(preStat.st_dev)),
            mtimeNanoseconds: mtimeNanoseconds(from: preStat), byteSize: totalBytes,
            sha256Hex: hexString(from: hasher.finalize())
        )
    }

    private static func readSortedDirectoryEntries(dirFD: Int32, path: String) throws -> [String] {
        let dupFD = Darwin.fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0 else { throw posixOpenError(path: path, err: errno) }
        guard let dirPointer = Darwin.fdopendir(dupFD) else {
            let err = errno; Darwin.close(dupFD); throw posixOpenError(path: path, err: err)
        }
        defer { Darwin.closedir(dirPointer) }

        var names: [String] = []
        while true {
            errno = 0
            guard let entry = Darwin.readdir(dirPointer) else {
                if errno != 0 { throw posixOpenError(path: path, err: errno) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: Int(entry.pointee.d_namlen)) {
                    String(decoding: UnsafeBufferPointer(start: $0, count: Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
            }
            if isValidSingleComponent(name) { names.append(name) }
        }
        return names.sorted()
    }

    private static func matchesRegularStat(_ lhs: Darwin.stat, _ rhs: Darwin.stat) -> Bool {
        matchesDirectoryStat(lhs, rhs) && lhs.st_size == rhs.st_size
    }

    private static func matchesDirectoryIdentity(_ lhs: Darwin.stat, _ rhs: Darwin.stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
            && (lhs.st_mode & S_IFMT) == S_IFDIR && (rhs.st_mode & S_IFMT) == S_IFDIR
    }

    private static func verifySnapshotsUnchanged(_ snapshots: [CapturedStatSnapshot]) throws {
        for snap in snapshots {
            guard let components = try? splitValidatedComponents(rawPath: snap.canonicalPath) else {
                throw FileManifestError.concurrentModification(snap.canonicalPath)
            }
            let rootFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard rootFD >= 0 else { throw FileManifestError.concurrentModification(snap.canonicalPath) }
            var openedFDs: [Int32] = [rootFD]
            defer { for fd in openedFDs.reversed() { Darwin.close(fd) } }
            var currentFD = rootFD
            for idx in 0..<(components.count - 1) {
                let nextFD = Darwin.openat(currentFD, components[idx], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard nextFD >= 0 else { throw FileManifestError.concurrentModification(snap.canonicalPath) }
                openedFDs.append(nextFD)
                currentFD = nextFD
            }
            var nowStat = Darwin.stat()
            guard Darwin.fstatat(currentFD, components[components.count - 1], &nowStat, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw FileManifestError.concurrentModification(snap.canonicalPath)
            }
            switch snap.kind {
            case .regularFile:
                guard (nowStat.st_mode & S_IFMT) == S_IFREG, matchesRegularStat(snap.stat, nowStat) else {
                    throw FileManifestError.concurrentModification(snap.canonicalPath)
                }
            case .directory:
                guard matchesDirectoryIdentity(snap.stat, nowStat), matchesDirectoryStat(snap.stat, nowStat) else {
                    throw FileManifestError.concurrentModification(snap.canonicalPath)
                }
            }
        }
    }

    private static func matchesDirectoryStat(_ lhs: Darwin.stat, _ rhs: Darwin.stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
            && (lhs.st_mode & S_IFMT) == (rhs.st_mode & S_IFMT)
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private static func mtimeNanoseconds(from st: Darwin.stat) -> Int64 {
        Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
    }

    private static func decodeNullTerminatedUTF8(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func canonicalPathForFD(_ fd: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard Darwin.fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
        return decodeNullTerminatedUTF8(buf)
    }

    private static func readLinkAt(dirFD: Int32, name: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = Darwin.readlinkat(dirFD, name, &buf, buf.count - 1)
        guard count > 0 else { return nil }
        buf[count] = 0
        return decodeNullTerminatedUTF8(buf)
    }

    private static func mapDirectoryStepError(parentFD: Int32, name: String, path: String, err: Int32) -> FileManifestError {
        if err == ELOOP { return .symlinkNotAllowed(path) }
        if err == ENOENT { return .missingPath(path) }
        if err == ENOTDIR {
            var st = Darwin.stat()
            if Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                return .symlinkNotAllowed(path)
            }
        }
        return posixOpenError(path: path, err: err)
    }

    private static func mapLeafOpenError(parentFD: Int32, name: String, path: String, err: Int32) -> FileManifestError {
        if err == ELOOP { return .symlinkNotAllowed(path) }
        if err == ENOENT { return .missingPath(path) }
        if err == EOPNOTSUPP || err == ENXIO {
            var st = Darwin.stat()
            if Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                let kind = st.st_mode & S_IFMT
                if kind == S_IFLNK { return .symlinkNotAllowed(path) }
                if kind != S_IFREG && kind != S_IFDIR { return .unsupportedFileType(path) }
            }
        }
        return posixOpenError(path: path, err: err)
    }

    private static func posixOpenError(path: String, err: Int32) -> FileManifestError {
        if err == ENOENT { return .missingPath(path) }
        if err == ELOOP { return .symlinkNotAllowed(path) }
        return .unreadableFile(path, String(cString: strerror(err)))
    }
}
