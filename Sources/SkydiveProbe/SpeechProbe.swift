import AVFAudio
import AVFoundation
import CoreMedia
import Foundation
import Speech

enum SpeechProbe {
    private static let benchmarkUtterance =
        "ナンバーズを前に出して、グラフの種類を棒グラフに変えてから凡例を右に配置してください。"

    static func collect(
        installAssets: Bool,
        enableBenchmark: Bool
    ) async -> SpeechReport {
        let isAvailable = SpeechTranscriber.isAvailable
        let supportedLocalesRaw = await SpeechTranscriber.supportedLocales
        var installedLocalesRaw = await SpeechTranscriber.installedLocales

        let requestedJa = Locale(identifier: "ja_JP")
        let requestedEn = Locale(identifier: "en_US")
        let resolvedJa = await SpeechTranscriber.supportedLocale(equivalentTo: requestedJa) ?? requestedJa
        let resolvedEn = await SpeechTranscriber.supportedLocale(equivalentTo: requestedEn) ?? requestedEn

        var jaStatus = await AssetInventory.status(
            forModules: [SpeechTranscriber(locale: resolvedJa, preset: .progressiveTranscription)]
        )
        var enStatus = await AssetInventory.status(
            forModules: [SpeechTranscriber(locale: resolvedEn, preset: .progressiveTranscription)]
        )

        var assetInstallReport: SpeechAssetInstallReport?
        if installAssets {
            var entries: [SpeechLocaleInstallEntry] = []

            let jaInstall = await attemptAssetInstall(
                requestedIdentifier: "ja_JP",
                resolvedLocale: resolvedJa,
                initialStatus: jaStatus
            )
            entries.append(jaInstall)

            if enStatus != .unsupported {
                let enInstall = await attemptAssetInstall(
                    requestedIdentifier: "en_US",
                    resolvedLocale: resolvedEn,
                    initialStatus: enStatus
                )
                entries.append(enInstall)
            } else {
                entries.append(
                    SpeechLocaleInstallEntry(
                        locale: "en_US",
                        resolvedLocale: resolvedEn.identifier,
                        statusBefore: describeAssetStatus(enStatus),
                        requestCreated: false,
                        outcome: "unsupported",
                        statusAfter: describeAssetStatus(enStatus),
                        durationMs: 0.0,
                        error: nil
                    )
                )
            }

            installedLocalesRaw = await SpeechTranscriber.installedLocales
            jaStatus = await AssetInventory.status(
                forModules: [SpeechTranscriber(locale: resolvedJa, preset: .progressiveTranscription)]
            )
            enStatus = await AssetInventory.status(
                forModules: [SpeechTranscriber(locale: resolvedEn, preset: .progressiveTranscription)]
            )

            let anyError = entries.contains(where: { $0.error != nil })
            assetInstallReport = SpeechAssetInstallReport(
                status: anyError ? "completed_with_errors" : "completed",
                locales: entries
            )
        }

        let jaInstalled = (jaStatus == .installed) || containsLanguage("ja", in: installedLocalesRaw)
        let benchmarkReport: SpeechBenchmarkReport

        if !enableBenchmark {
            benchmarkReport = skippedBenchmark(reason: "Disabled via --no-speech-benchmark")
        } else if !isAvailable {
            benchmarkReport = skippedBenchmark(reason: "SpeechTranscriber.isAvailable is false")
        } else if !jaInstalled {
            benchmarkReport = skippedBenchmark(
                reason: "ja_JP speech assets not installed (jaJPStatus=\(describeAssetStatus(jaStatus))); pass --install-speech-assets to install"
            )
        } else {
            benchmarkReport = await runProgressiveBenchmark(jaLocale: resolvedJa)
        }

        return SpeechReport(
            isAvailable: isAvailable,
            supportedLocales: supportedLocalesRaw.map(\.identifier).sorted(),
            installedLocales: installedLocalesRaw.map(\.identifier).sorted(),
            jaJPStatus: describeAssetStatus(jaStatus),
            enUSStatus: describeAssetStatus(enStatus),
            assetInstall: assetInstallReport,
            benchmark: benchmarkReport
        )
    }

    private static func describeAssetStatus(_ status: AssetInventory.Status) -> String {
        switch status {
        case .unsupported:
            return "unsupported"
        case .downloading:
            return "downloading"
        case .supported:
            return "supported"
        case .installed:
            return "installed"
        @unknown default:
            return "unknown(\(status))"
        }
    }

    private static func containsLanguage(_ languagePrefix: String, in locales: [Locale]) -> Bool {
        let lower = languagePrefix.lowercased()
        return locales.contains { loc in
            let id = loc.identifier.lowercased()
            return id == lower || id.hasPrefix("\(lower)_") || id.hasPrefix("\(lower)-")
        }
    }

    private static func attemptAssetInstall(
        requestedIdentifier: String,
        resolvedLocale: Locale,
        initialStatus: AssetInventory.Status
    ) async -> SpeechLocaleInstallEntry {
        let start = ContinuousClock.now
        let statusBefore = describeAssetStatus(initialStatus)

        if initialStatus == .unsupported {
            return SpeechLocaleInstallEntry(
                locale: requestedIdentifier,
                resolvedLocale: resolvedLocale.identifier,
                statusBefore: statusBefore,
                requestCreated: false,
                outcome: "unsupported",
                statusAfter: statusBefore,
                durationMs: ProbeTiming.elapsedMs(since: start),
                error: nil
            )
        }

        let module = SpeechTranscriber(locale: resolvedLocale, preset: .progressiveTranscription)

        do {
            _ = try? await AssetInventory.reserve(locale: resolvedLocale)
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
                let after = await AssetInventory.status(forModules: [module])
                return SpeechLocaleInstallEntry(
                    locale: requestedIdentifier,
                    resolvedLocale: resolvedLocale.identifier,
                    statusBefore: statusBefore,
                    requestCreated: false,
                    outcome: after == .installed ? "already_installed" : "no_request_needed",
                    statusAfter: describeAssetStatus(after),
                    durationMs: ProbeTiming.elapsedMs(since: start),
                    error: nil
                )
            }

            try await request.downloadAndInstall()
            let after = await AssetInventory.status(forModules: [module])
            return SpeechLocaleInstallEntry(
                locale: requestedIdentifier,
                resolvedLocale: resolvedLocale.identifier,
                statusBefore: statusBefore,
                requestCreated: true,
                outcome: after == .installed ? "installed" : describeAssetStatus(after),
                statusAfter: describeAssetStatus(after),
                durationMs: ProbeTiming.elapsedMs(since: start),
                error: nil
            )
        } catch {
            let after = await AssetInventory.status(forModules: [module])
            return SpeechLocaleInstallEntry(
                locale: requestedIdentifier,
                resolvedLocale: resolvedLocale.identifier,
                statusBefore: statusBefore,
                requestCreated: true,
                outcome: "failed",
                statusAfter: describeAssetStatus(after),
                durationMs: ProbeTiming.elapsedMs(since: start),
                error: String(describing: error)
            )
        }
    }

    private static func skippedBenchmark(reason: String) -> SpeechBenchmarkReport {
        SpeechBenchmarkReport(
            status: "skipped",
            firstPartialMs: nil,
            finalMs: nil,
            postAudioEndFinalMs: nil,
            prepareMs: nil,
            audioDurationMs: nil,
            voiceUsed: nil,
            expectedText: nil,
            transcript: nil,
            volatileResultCount: 0,
            finalResultCount: 0,
            reason: reason,
            error: nil
        )
    }

    private static func discoverJapaneseSayVoice() async -> (voice: String?, failureReason: String?) {
        let voicesCapture = await ProcessRunner.run(
            executablePath: "/usr/bin/say",
            arguments: ["-v", "?"],
            timeoutSeconds: 10.0
        )
        guard voicesCapture.launchError == nil, voicesCapture.exitCode == 0 else {
            return (nil, "/usr/bin/say -v ? failed: \(voicesCapture.combinedTrimmedOutput)")
        }

        var jaVoices: [String] = []
        for rawLine in voicesCapture.stdout.split(whereSeparator: \.isNewline) {
            let beforeComment = rawLine.split(separator: "#", maxSplits: 1).first ?? Substring()
            let trimmed = beforeComment.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            guard let splitIdx = trimmed.lastIndex(where: \.isWhitespace) else { continue }
            let localeToken = trimmed[trimmed.index(after: splitIdx)...]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let voiceName = trimmed[..<splitIdx].trimmingCharacters(in: .whitespaces)
            guard !voiceName.isEmpty else { continue }

            if localeToken == "ja_jp" || localeToken == "ja-jp" || localeToken == "ja" || localeToken.hasPrefix("ja_") || localeToken.hasPrefix("ja-") {
                jaVoices.append(voiceName)
            }
        }

        if jaVoices.isEmpty {
            return (nil, "No Japanese voice available in /usr/bin/say -v ?")
        }

        let preferredOrder = ["Kyoko", "Otoya"]
        for preferred in preferredOrder {
            if let exact = jaVoices.first(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return (exact, nil)
            }
            if let matched = jaVoices.first(where: { matchesPreferredVoiceName($0, preferred: preferred) }) {
                return (matched, nil)
            }
        }

        let noveltyBaseNames: Set<String> = [
            "albert", "bad news", "bahh", "bells", "boing", "bubbles", "cellos",
            "eddy", "flo", "good news", "grandma", "grandpa", "jester", "organ",
            "reed", "rocko", "sandy", "shelley", "superstar", "trinoids",
            "whisper", "wobble", "zarvox"
        ]
        if let standardVoice = jaVoices.first(where: { !noveltyBaseNames.contains(extractVoiceBaseName($0).lowercased()) }) {
            return (standardVoice, nil)
        }
        return (jaVoices[0], nil)
    }

    private static func extractVoiceBaseName(_ voiceName: String) -> String {
        voiceName
            .split(separator: "(", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? voiceName
    }

    private static func matchesPreferredVoiceName(_ voiceName: String, preferred: String) -> Bool {
        if voiceName.caseInsensitiveCompare(preferred) == .orderedSame {
            return true
        }
        let baseName = extractVoiceBaseName(voiceName)
        if baseName.caseInsensitiveCompare(preferred) == .orderedSame {
            return true
        }
        let lowerVoice = voiceName.lowercased()
        let lowerPreferred = preferred.lowercased()
        return lowerVoice.hasPrefix(lowerPreferred + " ") || lowerVoice.hasPrefix(lowerPreferred + "(")
    }

    private struct TimedChunkBatch: Sendable {
        var offsetMs: Int
        var inputs: [AnalyzerInput]
    }

    private struct StreamPassOutput: Sendable {
        var firstPartialMs: Double?
        var finalMs: Double?
        var feedCompletedMs: Double?
        var transcript: String
        var volatileCount: Int
        var finalCount: Int
    }

    private enum StreamWorkerResult: Sendable {
        case transcribed(
            firstPartialMs: Double?,
            finalMs: Double?,
            transcript: String,
            volatileCount: Int,
            finalCount: Int
        )
        case fed(feedCompletedMs: Double)
        case analyzed
    }

    private struct BenchmarkTimeoutError: Error {}

    private static func runProgressiveBenchmark(jaLocale: Locale) async -> SpeechBenchmarkReport {
        let (jaVoice, voiceFailure) = await discoverJapaneseSayVoice()
        guard let jaVoice else {
            return skippedBenchmark(reason: voiceFailure ?? "No Japanese voice available in /usr/bin/say")
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("skydive-speech-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return SpeechBenchmarkReport(
                status: "failed",
                firstPartialMs: nil,
                finalMs: nil,
                postAudioEndFinalMs: nil,
                prepareMs: nil,
                audioDurationMs: nil,
                voiceUsed: jaVoice,
                expectedText: benchmarkUtterance,
                transcript: nil,
                volatileResultCount: 0,
                finalResultCount: 0,
                reason: "Failed to create scratch audio directory",
                error: error.localizedDescription
            )
        }
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let audioURL = tempDir.appendingPathComponent("ja_probe.aiff")
        let sayResult = await ProcessRunner.run(
            executablePath: "/usr/bin/say",
            arguments: ["-v", jaVoice, "-o", audioURL.path, benchmarkUtterance],
            timeoutSeconds: 20.0
        )
        guard sayResult.launchError == nil,
              sayResult.exitCode == 0,
              fm.fileExists(atPath: audioURL.path) else {
            return SpeechBenchmarkReport(
                status: "failed",
                firstPartialMs: nil,
                finalMs: nil,
                postAudioEndFinalMs: nil,
                prepareMs: nil,
                audioDurationMs: nil,
                voiceUsed: jaVoice,
                expectedText: benchmarkUtterance,
                transcript: nil,
                volatileResultCount: 0,
                finalResultCount: 0,
                reason: "/usr/bin/say synthesis failed",
                error: sayResult.combinedTrimmedOutput
            )
        }

        do {
            _ = try? await AssetInventory.reserve(locale: jaLocale)

            let transcriber = SpeechTranscriber(locale: jaLocale, preset: .progressiveTranscription)
            let audioFile = try AVAudioFile(forReading: audioURL)
            let sourceFormat = audioFile.processingFormat
            let totalFrames = audioFile.length
            let audioDurationMs = sourceFormat.sampleRate > 0
                ? ProbeTiming.roundTo3((Double(totalFrames) / sourceFormat.sampleRate) * 1_000.0)
                : 0.0

            let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber],
                considering: sourceFormat
            ) ?? sourceFormat

            let chunkBatches = try buildAnalyzerChunkBatches(
                audioFile: audioFile,
                sourceFormat: sourceFormat,
                analyzerFormat: analyzerFormat
            )

            guard !chunkBatches.isEmpty else {
                return SpeechBenchmarkReport(
                    status: "failed",
                    firstPartialMs: nil,
                    finalMs: nil,
                    postAudioEndFinalMs: nil,
                    prepareMs: nil,
                    audioDurationMs: audioDurationMs,
                    voiceUsed: jaVoice,
                    expectedText: benchmarkUtterance,
                    transcript: nil,
                    volatileResultCount: 0,
                    finalResultCount: 0,
                    reason: "Synthesized audio yielded 0 analyzer input chunks",
                    error: nil
                )
            }

            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let prepareStart = ContinuousClock.now
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            let prepareMs = ProbeTiming.elapsedMs(since: prepareStart)

            let (inputStream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
            let streamStart = ContinuousClock.now

            let output = try await withThrowingTaskGroup(of: StreamPassOutput.self) { outerGroup in
                outerGroup.addTask { [analyzer, transcriber, inputStream, continuation, chunkBatches, streamStart] in
                    try await executeStreamWorkers(
                        analyzer: analyzer,
                        transcriber: transcriber,
                        inputStream: inputStream,
                        continuation: continuation,
                        chunkBatches: chunkBatches,
                        streamStart: streamStart
                    )
                }
                outerGroup.addTask {
                    try await Task.sleep(for: .seconds(25))
                    throw BenchmarkTimeoutError()
                }

                do {
                    guard let first = try await outerGroup.next() else {
                        throw BenchmarkTimeoutError()
                    }
                    outerGroup.cancelAll()
                    return first
                } catch {
                    continuation.finish()
                    await analyzer.cancelAndFinishNow()
                    outerGroup.cancelAll()
                    throw error
                }
            }

            guard let verifiedFinalMs = output.finalMs, output.finalCount > 0 else {
                return SpeechBenchmarkReport(
                    status: "incomplete",
                    firstPartialMs: output.firstPartialMs,
                    finalMs: nil,
                    postAudioEndFinalMs: nil,
                    prepareMs: prepareMs,
                    audioDurationMs: audioDurationMs,
                    voiceUsed: jaVoice,
                    expectedText: benchmarkUtterance,
                    transcript: output.transcript.isEmpty ? nil : output.transcript,
                    volatileResultCount: output.volatileCount,
                    finalResultCount: output.finalCount,
                    reason: "SpeechTranscriber stream ended without emitting a final (isFinal == true) result",
                    error: "MissingFinalResult"
                )
            }

            let postAudioFinalMs: Double? = {
                guard let feedEndMs = output.feedCompletedMs else {
                    return nil
                }
                return ProbeTiming.roundTo3(max(0.0, verifiedFinalMs - feedEndMs))
            }()

            return SpeechBenchmarkReport(
                status: "completed",
                firstPartialMs: output.firstPartialMs,
                finalMs: verifiedFinalMs,
                postAudioEndFinalMs: postAudioFinalMs,
                prepareMs: prepareMs,
                audioDurationMs: audioDurationMs,
                voiceUsed: jaVoice,
                expectedText: benchmarkUtterance,
                transcript: output.transcript,
                volatileResultCount: output.volatileCount,
                finalResultCount: output.finalCount,
                reason: output.firstPartialMs == nil
                    ? "Completed without distinct non-final volatile emission before finalization"
                    : nil,
                error: nil
            )
        } catch is BenchmarkTimeoutError {
            return SpeechBenchmarkReport(
                status: "failed",
                firstPartialMs: nil,
                finalMs: nil,
                postAudioEndFinalMs: nil,
                prepareMs: nil,
                audioDurationMs: nil,
                voiceUsed: jaVoice,
                expectedText: benchmarkUtterance,
                transcript: nil,
                volatileResultCount: 0,
                finalResultCount: 0,
                reason: "SpeechAnalyzer progressive benchmark timed out after 25s",
                error: "BenchmarkTimeoutError"
            )
        } catch {
            return SpeechBenchmarkReport(
                status: "failed",
                firstPartialMs: nil,
                finalMs: nil,
                postAudioEndFinalMs: nil,
                prepareMs: nil,
                audioDurationMs: nil,
                voiceUsed: jaVoice,
                expectedText: benchmarkUtterance,
                transcript: nil,
                volatileResultCount: 0,
                finalResultCount: 0,
                reason: "SpeechAnalyzer benchmark threw an error",
                error: String(describing: error)
            )
        }
    }

    private static func buildAnalyzerChunkBatches(
        audioFile: AVAudioFile,
        sourceFormat: AVAudioFormat,
        analyzerFormat: AVAudioFormat
    ) throws -> [TimedChunkBatch] {
        let converter = AnalyzerInputConverter(analyzerFormat: analyzerFormat)
        let sampleRate = sourceFormat.sampleRate
        let sliceFrames = AVAudioFrameCount(max(256, Int((sampleRate * 0.1).rounded())))
        var chunkBatches: [TimedChunkBatch] = []
        var sliceIndex = 0

        while audioFile.framePosition < audioFile.length {
            let sliceStartFrame = audioFile.framePosition
            let remaining = AVAudioFrameCount(min(Int64(sliceFrames), audioFile.length - sliceStartFrame))
            guard remaining > 0,
                  let pcmBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: remaining) else {
                break
            }
            try audioFile.read(into: pcmBuffer, frameCount: remaining)
            guard pcmBuffer.frameLength > 0 else { break }

            let offsetMs = sampleRate > 0
                ? Int(((Double(sliceStartFrame) / sampleRate) * 1_000.0).rounded())
                : (sliceIndex * 100)
            sliceIndex += 1

            let converted = try converter.convert(pcmBuffer, at: nil)
            if !converted.isEmpty {
                chunkBatches.append(TimedChunkBatch(offsetMs: offsetMs, inputs: converted))
            }
        }
        let flushed = try converter.flush()
        if !flushed.isEmpty {
            if !chunkBatches.isEmpty {
                chunkBatches[chunkBatches.count - 1].inputs.append(contentsOf: flushed)
            } else {
                chunkBatches.append(TimedChunkBatch(offsetMs: 0, inputs: flushed))
            }
        }
        return chunkBatches
    }

    private static func executeStreamWorkers(
        analyzer: SpeechAnalyzer,
        transcriber: SpeechTranscriber,
        inputStream: AsyncStream<AnalyzerInput>,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        chunkBatches: [TimedChunkBatch],
        streamStart: ContinuousClock.Instant
    ) async throws -> StreamPassOutput {
        try await withThrowingTaskGroup(of: StreamWorkerResult.self) { group in
            group.addTask { [transcriber, streamStart] in
                var firstPartialMs: Double?
                var lastFinalMs: Double?
                var finalizedSegments: [String] = []
                var latestVolatile = ""
                var volatileCount = 0
                var finalCount = 0

                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let nowMs = ProbeTiming.elapsedMs(since: streamStart)

                    if result.isFinal {
                        finalCount += 1
                        lastFinalMs = nowMs
                        finalizedSegments.append(text)
                        latestVolatile = ""
                    } else {
                        volatileCount += 1
                        if firstPartialMs == nil {
                            firstPartialMs = nowMs
                        }
                        latestVolatile = text
                    }
                }

                var combined = finalizedSegments.joined()
                if combined.isEmpty && !latestVolatile.isEmpty {
                    combined = latestVolatile
                }
                return .transcribed(
                    firstPartialMs: firstPartialMs,
                    finalMs: lastFinalMs,
                    transcript: combined,
                    volatileCount: volatileCount,
                    finalCount: finalCount
                )
            }

            group.addTask { [analyzer, inputStream] in
                if let endTime = try await analyzer.analyzeSequence(inputStream) {
                    try await analyzer.finalizeAndFinish(through: endTime)
                } else {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                return .analyzed
            }

            group.addTask { [continuation, chunkBatches, streamStart] in
                defer { continuation.finish() }
                for batch in chunkBatches {
                    if batch.offsetMs > 0 {
                        let deadline = streamStart.advanced(by: .milliseconds(batch.offsetMs))
                        if ContinuousClock.now < deadline {
                            try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous)
                        }
                    }
                    for item in batch.inputs {
                        continuation.yield(item)
                    }
                }
                let feedDoneMs = ProbeTiming.elapsedMs(since: streamStart)
                return .fed(feedCompletedMs: feedDoneMs)
            }

            var output = StreamPassOutput(
                firstPartialMs: nil,
                finalMs: nil,
                feedCompletedMs: nil,
                transcript: "",
                volatileCount: 0,
                finalCount: 0
            )

            for try await item in group {
                switch item {
                case .transcribed(let firstPartial, let finalMs, let transcript, let volatileCount, let finalCount):
                    output.firstPartialMs = firstPartial
                    output.finalMs = finalMs
                    output.transcript = transcript
                    output.volatileCount = volatileCount
                    output.finalCount = finalCount
                case .fed(let feedCompletedMs):
                    output.feedCompletedMs = feedCompletedMs
                case .analyzed:
                    break
                }
            }

            return output
        }
    }
}
