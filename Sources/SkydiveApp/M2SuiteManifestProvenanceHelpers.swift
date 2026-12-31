import Darwin
import Foundation
import SkydiveCore
import SkydiveEval

// MARK: - Contained File Discovery & Provenance Helpers

extension M2SuiteManifestCoordinator {
    static func hasAllFourPrimaryJSONLFiles(in evalDir: URL) -> Bool {
        let hasT1 = isContainedRegularFile("t1-runs.jsonl", in: evalDir)
        let hasT3 = isContainedRegularFile("t3-runs.jsonl", in: evalDir)
        let hasT7 = isContainedRegularFile("t7-runs.jsonl", in: evalDir)
        let hasT4 = (resolveT4FileName(in: evalDir) != nil)
        return hasT1 && hasT3 && hasT7 && hasT4
    }

    static func resolveT4FileName(in evalDir: URL) -> String? {
        for candidate in ["t4-regression.jsonl", "t4-runs.jsonl"] {
            if isContainedRegularFile(candidate, in: evalDir) {
                return candidate
            }
        }
        return nil
    }

    private static func isContainedRegularFile(_ fileName: String, in evalDir: URL) -> Bool {
        guard let url = try? M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: fileName,
            requireSinglePathComponent: true
        ) else {
            return false
        }
        var st = Darwin.stat()
        return Darwin.lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func validateContainedSidecarURL(
        in evalDir: URL,
        sidecarFileName: String
    ) throws -> URL {
        let resolvedURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: sidecarFileName,
            requireSinglePathComponent: true
        )
        guard sidecarFileName.hasPrefix("m2-metrics-"),
              sidecarFileName.hasSuffix(".jsonl") else {
            throw M2EvidenceError.manifestVerificationFailed(
                "Invalid M2 sidecar filename '\(sidecarFileName)'; expected 'm2-metrics-<YYYYMMDD>.jsonl'"
            )
        }
        return resolvedURL
    }

    static func resolveSidecarFileName(in evalDir: URL) throws -> String {
        let sessionURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M2SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        )
        if FileManager.default.fileExists(atPath: sessionURL.path),
           let data = try? Data(contentsOf: sessionURL),
           let session = try? JSONDecoder().decode(M2SuiteSessionMetadata.self, from: data) {
            let sessionSidecarURL = try validateContainedSidecarURL(
                in: evalDir,
                sidecarFileName: session.sidecarFileName
            )
            var st = Darwin.stat()
            if Darwin.lstat(sessionSidecarURL.path, &st) == 0,
               (st.st_mode & S_IFMT) == S_IFREG {
                return session.sidecarFileName
            }
        }

        let contents = (try? FileManager.default.contentsOfDirectory(atPath: evalDir.path)) ?? []
        let sidecars = contents
            .filter { $0.hasPrefix("m2-metrics-") && $0.hasSuffix(".jsonl") }
            .sorted()
        guard let latest = sidecars.last else {
            throw M2EvidenceError.manifestVerificationFailed(
                "Missing M2 sidecar JSONL ('m2-metrics-<YYYYMMDD>.jsonl') in evaluation directory"
            )
        }
        let latestURL = try validateContainedSidecarURL(
            in: evalDir,
            sidecarFileName: latest
        )
        var latestStat = Darwin.stat()
        guard Darwin.lstat(latestURL.path, &latestStat) == 0,
              (latestStat.st_mode & S_IFMT) == S_IFREG else {
            throw M2EvidenceError.manifestVerificationFailed(
                "Sidecar '\(latest)' is missing or not a regular file"
            )
        }
        return latest
    }

    static func cleanStaleSuiteArtifacts(in evalDir: URL) {
        let fm = FileManager.default
        let fixedFiles = [
            "t1-runs.jsonl",
            "t3-runs.jsonl",
            "t7-runs.jsonl",
            "t4-regression.jsonl",
            "t4-runs.jsonl",
            M2SuiteSummaryReport.fileName,
            "m2-suite-manifest.json",
            M2SuiteSessionMetadata.sessionFileName
        ]
        for file in fixedFiles {
            let url = evalDir.appendingPathComponent(file, isDirectory: false)
            var st = Darwin.stat()
            if Darwin.lstat(url.path, &st) == 0 {
                try? fm.removeItem(at: url)
            }
        }
        if let entries = try? fm.contentsOfDirectory(atPath: evalDir.path) {
            for entry in entries where entry.hasPrefix("m2-metrics-") && entry.hasSuffix(".jsonl") {
                try? fm.removeItem(at: evalDir.appendingPathComponent(entry, isDirectory: false))
            }
        }
    }

    static func ensureDirectory0700(_ dirURL: URL) throws {
        if !FileManager.default.fileExists(atPath: dirURL.path) {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }
    }

    static func writeSessionMetadata(_ metadata: M2SuiteSessionMetadata, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(metadata)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        _ = Darwin.chmod(url.path, mode_t(0o600))
    }

    static func earliestModificationDate(of urls: [URL]) -> Date? {
        var earliest: Date?
        for url in urls {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let mtime = attrs[.modificationDate] as? Date {
                if let current = earliest {
                    if mtime < current { earliest = mtime }
                } else {
                    earliest = mtime
                }
            }
        }
        return earliest
    }

    static func locateRepositoryRoot() -> URL? {
        var starts: [URL] = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        ]
        if let arg0 = CommandLine.arguments.first {
            starts.append(URL(fileURLWithPath: arg0).standardizedFileURL.deletingLastPathComponent())
        }
        starts.append(Bundle.main.bundleURL.standardizedFileURL)

        for start in starts {
            var cursor = start
            for _ in 0..<10 {
                let pkg = cursor.appendingPathComponent("Package.swift", isDirectory: false)
                let baseline = cursor.appendingPathComponent("docs/host-baseline.json", isDirectory: false)
                if FileManager.default.fileExists(atPath: pkg.path),
                   FileManager.default.fileExists(atPath: baseline.path) {
                    return cursor
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }

    static func resolveGitState(repoRootURL: URL?) -> (sha: String, dirty: Bool) {
        let gitURL = URL(fileURLWithPath: "/usr/bin/git", isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: gitURL.path) else {
            return ("unknown", false)
        }
        let cwd = repoRootURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let shaRes = runShortCommand(executableURL: gitURL, arguments: ["rev-parse", "HEAD"], currentDirectoryURL: cwd)
        let sha = shaRes.status == 0
            ? shaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            : "unknown"
        let statusRes = runShortCommand(
            executableURL: gitURL,
            arguments: ["status", "--porcelain"],
            currentDirectoryURL: cwd
        )
        let dirty = !statusRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (sha.isEmpty ? "unknown" : sha, dirty)
    }

    static func resolveSkydiveBundleCDHash(repoRootURL: URL?) -> String {
        let codesignURL = URL(fileURLWithPath: "/usr/bin/codesign", isDirectory: false)
        var candidates: [URL] = []
        let mainBundle = Bundle.main.bundleURL.standardizedFileURL
        if mainBundle.pathExtension == "app" {
            candidates.append(mainBundle)
        }
        if let repoRootURL {
            candidates.append(repoRootURL.appendingPathComponent(".build/adhoc-apps/Skydive.app", isDirectory: true))
        }
        if let arg0 = CommandLine.arguments.first {
            candidates.append(URL(fileURLWithPath: arg0).standardizedFileURL)
        }

        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            let res = runShortCommand(
                executableURL: codesignURL,
                arguments: ["-dv", "--verbose=4", candidate.path],
                currentDirectoryURL: nil
            )
            let combined = "\(res.stdout)\n\(res.stderr)"
            for line in combined.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("CDHash=") {
                    let hash = String(trimmed.dropFirst("CDHash=".count))
                    if !hash.isEmpty {
                        return hash
                    }
                }
            }
            if candidate.pathExtension != "app",
               let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: candidate).sha256 {
                return "unsigned-sha256:\(digest)"
            }
        }
        return "unresolved-cdhash"
    }

    static func resolveFixtureBinarySHA256s(repoRootURL: URL?) -> [String: String] {
        var hashes: [String: String] = [:]
        if let gridURL = resolveGridFixtureExecutableURL(repoRootURL: repoRootURL),
           let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: gridURL).sha256 {
            hashes["SkydiveGridFixture"] = digest
        }
        if let chartURL = try? M2FixtureExecutableLocator.resolveChartFixtureExecutable(overrideURL: nil),
           let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: chartURL).sha256 {
            hashes["SkydiveChartFixture"] = digest
        }
        if let editorURL = try? M2FixtureExecutableLocator.resolveEditorFixtureExecutable(overrideURL: nil),
           let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: editorURL).sha256 {
            hashes["SkydiveEditorFixture"] = digest
        }
        if let canvasURL = try? M2FixtureExecutableLocator.resolveCanvasFixtureExecutable(overrideURL: nil),
           let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: canvasURL).sha256 {
            hashes["SkydiveCanvasFixture"] = digest
        }
        if let injectorURL = try? M2FixtureExecutableLocator.resolveHIDInjectorExecutable(overrideURL: nil),
           let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: injectorURL).sha256 {
            hashes["SkydiveHIDInjector"] = digest
        }

        if let repoRootURL {
            for name in [
                "SkydiveGridFixture",
                "SkydiveChartFixture",
                "SkydiveEditorFixture",
                "SkydiveCanvasFixture",
                "SkydiveHIDInjector"
            ] where hashes[name] == nil {
                let packagedAppBin = repoRootURL
                    .appendingPathComponent(".build/adhoc-apps/\(name).app/Contents/MacOS/\(name)")
                let packagedBin = repoRootURL
                    .appendingPathComponent(".build/adhoc-apps/\(name)")
                for candidate in [packagedAppBin, packagedBin] where FileManager.default.isExecutableFile(atPath: candidate.path) {
                    if let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: candidate).sha256 {
                        hashes[name] = digest
                        break
                    }
                }
            }
        }
        return hashes
    }

    private static func resolveGridFixtureExecutableURL(repoRootURL: URL?) -> URL? {
        var searchDirs: [URL] = []
        let mainBundleURL = Bundle.main.bundleURL.standardizedFileURL
        if mainBundleURL.pathExtension == "app" {
            searchDirs.append(mainBundleURL.deletingLastPathComponent())
            searchDirs.append(mainBundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true))
            searchDirs.append(mainBundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true))
        } else {
            searchDirs.append(mainBundleURL)
        }
        if let arg0 = CommandLine.arguments.first {
            let execDir = URL(fileURLWithPath: arg0, isDirectory: false)
                .standardizedFileURL
                .deletingLastPathComponent()
            if !searchDirs.contains(execDir) {
                searchDirs.append(execDir)
            }
        }
        var roots: [URL] = []
        if let repoRootURL {
            roots.append(repoRootURL.standardizedFileURL)
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true).standardizedFileURL
        if !roots.contains(cwd) {
            roots.append(cwd)
        }
        for root in roots {
            for rel in [
                ".build/adhoc-apps",
                ".build/arm64-apple-macosx/release",
                ".build/release",
                ".build/arm64-apple-macosx/debug",
                ".build/debug"
            ] {
                let candidateDir = root.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
                if !searchDirs.contains(candidateDir) {
                    searchDirs.append(candidateDir)
                }
            }
        }

        for dir in searchDirs {
            let appBundle = dir.appendingPathComponent("SkydiveGridFixture.app", isDirectory: true)
            if let bundleExec = Bundle(url: appBundle)?.executableURL,
               FileManager.default.isExecutableFile(atPath: bundleExec.path) {
                return bundleExec.standardizedFileURL
            }
            let fallbackBundleExec = appBundle
                .appendingPathComponent("Contents/MacOS/SkydiveGridFixture", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: fallbackBundleExec.path) {
                return fallbackBundleExec.standardizedFileURL
            }
            let directBin = dir.appendingPathComponent("SkydiveGridFixture", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: directBin.path) {
                return directBin.standardizedFileURL
            }
        }
        return nil
    }

    static func resolveHostMacOSVersion() -> (version: String, build: String) {
        let swVersURL = URL(fileURLWithPath: "/usr/bin/sw_vers", isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: swVersURL.path) else {
            return ("27.2.1", "26B131")
        }
        let verRes = runShortCommand(executableURL: swVersURL, arguments: ["-productVersion"], currentDirectoryURL: nil)
        let buildRes = runShortCommand(executableURL: swVersURL, arguments: ["-buildVersion"], currentDirectoryURL: nil)
        let ver = verRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let build = buildRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return (ver.isEmpty ? "27.2.1" : ver, build.isEmpty ? "26B131" : build)
    }

    static func resolveFoundationModelsMacroPluginSHA256(environment: [String: String]) -> String? {
        var candidates: [String] = []
        if let envPlugin = environment["SKYDIVE_FM_MACROS_PLUGIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envPlugin.isEmpty {
            candidates.append(envPlugin)
        }
        candidates.append(defaultMacroPluginPath)
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path, isDirectory: false)
            if let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: url).sha256 {
                return digest
            }
        }
        return nil
    }

    static func resolveM0BaselineSHA256(repoRootURL: URL?) -> String {
        if let repoRootURL {
            let baselineURL = repoRootURL.appendingPathComponent("docs/host-baseline.json", isDirectory: false)
            if let digest = try? M2SuiteManifestSealer.sha256HexOfFile(at: baselineURL).sha256 {
                return digest
            }
        }
        return "unresolved-m0-baseline"
    }

    private static func runShortCommand(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?
    ) -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        if let currentDirectoryURL {
            proc.currentDirectoryURL = currentDirectoryURL
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
