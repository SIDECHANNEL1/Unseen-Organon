import AVFAudio
import Darwin
import Foundation
import os
import SkydiveCore

// MARK: - M3 Speech Corpus Errors & Metadata Contracts (§3.8 #2, §5.3.2)

public enum M3SpeechCorpusError: Error, LocalizedError, Sendable, Equatable {
    case voiceUnavailable(localeIdentifier: String, detail: String)
    case synthesisFailed(utteranceID: String, detail: String)
    case invalidWAVFormat(fileName: String, sampleRateHz: Double, channelCount: UInt32, frameCount: Int64)
    case clause1DurationBelowLookaheadFloor(clause1EndOffsetMs: Int, requiredCeilingFloorMs: Int)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .voiceUnavailable(let locale, let detail):
            return "Local synthesis voice unavailable for \(locale): \(ScratchWorkspace.sanitizeArtifactString(detail))"
        case .synthesisFailed(let id, let detail):
            return "Failed to synthesize M3 utterance '\(id)': \(ScratchWorkspace.sanitizeArtifactString(detail))"
        case .invalidWAVFormat(let fileName, let sr, let ch, let frames):
            return "Invalid WAV format for '\(fileName)' (sampleRate=\(sr), channels=\(ch), frames=\(frames); expected 16000 Hz mono >0 frames)"
        case .clause1DurationBelowLookaheadFloor(let clause1Ms, let floorMs):
            return "T2 Clause 1 trimmed offset \(clause1Ms) ms + 350 ms = \(clause1Ms + 350) ms < required lookahead floor \(floorMs) ms"
        case .ioFailure(let detail):
            return "M3 speech corpus I/O error: \(ScratchWorkspace.sanitizeArtifactString(detail))"
        }
    }
}

public struct M3M8aCorpusItem: Sendable, Equatable, Codable, Identifiable {
    public var index: Int // 1..12
    public var id: String
    public var localeIdentifier: String // "ja_JP" or "en_US"
    public var expectedText: String
    /// Outer array is logical AND across marker groups; inner array is logical OR across accepted lexical forms.
    /// Empty outer array means this utterance is a clean non-negation utterance (not part of the 6/6 marker denominator).
    public var requiredMarkerGroups: [[String]]

    public init(
        index: Int,
        id: String,
        localeIdentifier: String,
        expectedText: String,
        requiredMarkerGroups: [[String]] = []
    ) {
        self.index = index
        self.id = id
        self.localeIdentifier = localeIdentifier
        self.expectedText = expectedText
        self.requiredMarkerGroups = requiredMarkerGroups
    }

    public var hasGradedNegationOrCorrectionMarkers: Bool {
        !requiredMarkerGroups.isEmpty
    }
}

public struct M3SynthesizedUtterance: Sendable, Equatable, Codable {
    public var id: String
    public var localeIdentifier: String
    public var expectedText: String
    public var wavFileURL: URL
    public var voiceUsed: String
    public var sampleRateHz: Double
    public var channelCount: Int
    public var totalFrameCount: Int
    public var durationMs: Double
    public var clause1EndOffsetMs: Int?
    public var requiredMarkerGroups: [[String]]

    public init(
        id: String,
        localeIdentifier: String,
        expectedText: String,
        wavFileURL: URL,
        voiceUsed: String,
        sampleRateHz: Double,
        channelCount: Int,
        totalFrameCount: Int,
        durationMs: Double,
        clause1EndOffsetMs: Int? = nil,
        requiredMarkerGroups: [[String]] = []
    ) {
        self.id = id
        self.localeIdentifier = localeIdentifier
        self.expectedText = expectedText
        self.wavFileURL = wavFileURL
        self.voiceUsed = voiceUsed
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
        self.totalFrameCount = totalFrameCount
        self.durationMs = durationMs
        self.clause1EndOffsetMs = clause1EndOffsetMs
        self.requiredMarkerGroups = requiredMarkerGroups
    }
}

// MARK: - Canonical 12-Utterance M8a Corpus & Deterministic 16 kHz Mono WAV Synthesizer

public enum M3SpeechCorpusGenerator {
    public static let canonicalSampleRateHz: Double = 16_000.0
    public static let canonicalSampleRateInt: Int = 16_000
    public static let t2Clause1Text = "テストメモを開いて"
    public static let t2Clause2Text = "あ、やっぱり削除しないでタイトルだけ完了に変えて"
    public static let t2FullDisplayUtterance = "テストメモを開いて…あ、やっぱり削除しないでタイトルだけ『完了』に変えて"
    /// Exact 450 ms (`7,200` zero-valued frames at `16,000 Hz`) inter-clause hesitation pause (`M3_PLAN.md` §3.8 #2).
    public static let t2InterClausePauseMs: Int = 450
    public static let t2InterClausePauseFrames16kHz: Int = 7_200
    public static let t2PreviewWindowSlackMs: Int = 350
    /// Minimum `clause1EndOffsetMs + 350 >= 1_250` lookahead ceiling floor (`M3_PLAN.md` §3.8 #2).
    public static let minimumT2PreviewCeilingMs: Int = 1_250
    public static let minimumT2Clause1TrimmedDurationMs: Int = 950

    public static let canonicalJaNormalizedCharacterCount: Int = 195
    public static let canonicalEnNormalizedCharacterCount: Int = 78
    public static let canonicalNegationMarkerUtteranceCount: Int = 6

    private static let excludedNoveltyVoiceBaseNames: Set<String> = [
        "albert", "bad news", "bahh", "bells", "boing", "bubbles", "cellos",
        "eddy", "flo", "fred", "good news", "grandma", "grandpa", "jester",
        "junior", "kathy", "organ", "ralph", "reed", "rocko", "sandy",
        "shelley", "superstar", "trinoids", "whisper", "wobble", "zarvox"
    ]

    /// Exact 12-utterance `M8a` corpus (`10` `ja_JP` = `195` normalized chars + `2` `en_US` = `78` normalized chars,
    /// `6/6` graded negation/correction utterances) defined in `M3_PLAN.md` §3.8 #2.
    public static let canonical12M8aCorpus: [M3M8aCorpusItem] = [
        M3M8aCorpusItem(
            index: 1,
            id: "ja_01_chart_where",
            localeIdentifier: "ja_JP",
            expectedText: "グラフの種類をどこで変える？",
            requiredMarkerGroups: []
        ),
        M3M8aCorpusItem(
            index: 2,
            id: "ja_02_chart_bar_bottom",
            localeIdentifier: "ja_JP",
            expectedText: "棒グラフにして凡例を下へ配置して",
            requiredMarkerGroups: []
        ),
        M3M8aCorpusItem(
            index: 3,
            id: "ja_03_chart_correction",
            localeIdentifier: "ja_JP",
            expectedText: "やっぱり凡例は右に変えてください",
            requiredMarkerGroups: [["やっぱり"]]
        ),
        M3M8aCorpusItem(
            index: 4,
            id: "ja_04_t2_negation_delete",
            localeIdentifier: "ja_JP",
            expectedText: "テストメモを開いて、やっぱり削除しないでタイトルだけ完了に変えて",
            requiredMarkerGroups: [["やっぱり"], ["削除しない"]]
        ),
        M3M8aCorpusItem(
            index: 5,
            id: "ja_05_negation_send",
            localeIdentifier: "ja_JP",
            expectedText: "下書きメールを開いて、まだ送信しないで件名だけ確認して",
            requiredMarkerGroups: [["送信しない"]]
        ),
        M3M8aCorpusItem(
            index: 6,
            id: "ja_06_negation_close",
            localeIdentifier: "ja_JP",
            expectedText: "設定ウィンドウを前に出して、閉じないでそのまま待って",
            requiredMarkerGroups: [["閉じない"], ["待って"]]
        ),
        M3M8aCorpusItem(
            index: 7,
            id: "ja_07_clear_annotations",
            localeIdentifier: "ja_JP",
            expectedText: "画面の注釈を消してください",
            requiredMarkerGroups: []
        ),
        M3M8aCorpusItem(
            index: 8,
            id: "ja_08_t9_override_legend",
            localeIdentifier: "ja_JP",
            expectedText: "今回はレジェンドを右にして",
            requiredMarkerGroups: []
        ),
        M3M8aCorpusItem(
            index: 9,
            id: "ja_09_note_title_update",
            localeIdentifier: "ja_JP",
            expectedText: "定例メモを開いてタイトルを議事録に変更して",
            requiredMarkerGroups: []
        ),
        M3M8aCorpusItem(
            index: 10,
            id: "ja_10_negation_clear",
            localeIdentifier: "ja_JP",
            expectedText: "そのハイライトは消さないで次の項目を見せて",
            requiredMarkerGroups: [["消さない"]]
        ),
        M3M8aCorpusItem(
            index: 11,
            id: "en_11_clear_annotations",
            localeIdentifier: "en_US",
            expectedText: "Clear all annotations on screen",
            requiredMarkerGroups: []
        ),
        M3M8aCorpusItem(
            index: 12,
            id: "en_12_negation_hold",
            localeIdentifier: "en_US",
            expectedText: "Open the test note, wait don't delete it, change the title to Done",
            requiredMarkerGroups: [["wait"], ["don't", "dont", "do not"]]
        )
    ]

    /// Synthesizes all 12 `M8a` progressive STT corpus WAVs (`16,000 Hz`, mono, `LEI16`) inside `directoryURL`.
    public static func synthesizeM8aCorpus(in directoryURL: URL) async throws -> [M3SynthesizedUtterance] {
        try ensureStrict0700Directory(at: directoryURL)
        let jaVoice = try await resolveLocalSayVoice(forLocaleIdentifier: "ja_JP")
        let enVoice = try await resolveLocalSayVoice(forLocaleIdentifier: "en_US")

        var results: [M3SynthesizedUtterance] = []
        results.reserveCapacity(canonical12M8aCorpus.count)

        for item in canonical12M8aCorpus {
            let isEnglish = item.localeIdentifier.lowercased().hasPrefix("en")
            let preferredVoice = isEnglish ? enVoice : jaVoice
            let wpm = isEnglish ? 175 : 175
            let wavURL = directoryURL.standardizedFileURL.appendingPathComponent("\(item.id).wav", isDirectory: false)
            let synth = try await synthesizeSingleUtteranceWAV(
                id: item.id,
                text: item.expectedText,
                localeIdentifier: item.localeIdentifier,
                outputWAVURL: wavURL,
                preferredSayVoice: preferredVoice,
                wordsPerMinute: wpm,
                requiredMarkerGroups: item.requiredMarkerGroups
            )
            results.append(synth)
        }
        return results
    }

    /// Synthesizes an arbitrary single-clause `16,000 Hz` mono `LEI16` `.wav` file and verifies its `AVAudioFile` header.
    public static func synthesizeUtteranceWAV(
        id: String,
        text: String,
        localeIdentifier: String = "ja_JP",
        in directoryURL: URL,
        wordsPerMinute: Int = 175,
        requiredMarkerGroups: [[String]] = []
    ) async throws -> M3SynthesizedUtterance {
        try ensureStrict0700Directory(at: directoryURL)
        let voice = try await resolveLocalSayVoice(forLocaleIdentifier: localeIdentifier)
        let wavURL = directoryURL.standardizedFileURL.appendingPathComponent("\(id).wav", isDirectory: false)
        return try await synthesizeSingleUtteranceWAV(
            id: id,
            text: text,
            localeIdentifier: localeIdentifier,
            outputWAVURL: wavURL,
            preferredSayVoice: voice,
            wordsPerMinute: wordsPerMinute,
            requiredMarkerGroups: requiredMarkerGroups
        )
    }

    /// Synthesizes the sample-accurate two-clause `T2-Negation` WAV (`Clause 1` + `450 ms` `7,200`-frame pause + `Clause 2`)
    /// guaranteeing trimmed `clause1EndOffsetMs >= 950` and `clause1EndOffsetMs + 350 >= 1_250` (`M3_PLAN.md` §3.8 #2).
    public static func synthesizeT2TwoClauseNegationWAV(
        in directoryURL: URL,
        fileName: String = "t2_two_clause_negation.wav"
    ) async throws -> M3SynthesizedUtterance {
        try ensureStrict0700Directory(at: directoryURL)
        let jaVoice = try await resolveLocalSayVoice(forLocaleIdentifier: "ja_JP")
        let tempDir = directoryURL.standardizedFileURL.appendingPathComponent("t2-splice-\(UUID().uuidString.lowercased())", isDirectory: true)
        try ensureStrict0700Directory(at: tempDir)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Synthesize Clause 1 starting at -r 165, stepping down automatically (-r 145, -r 125, -r 110) if needed
        // so trimmed Clause 1 acoustic duration is guaranteed >= 950 ms (clause1EndOffsetMs + 350 >= 1,250 ms).
        let candidateRates = [165, 145, 125, 110]
        var trimmedClause1Samples: [Int16] = []
        var usedVoice = jaVoice

        for rate in candidateRates {
            let clause1TempURL = tempDir.appendingPathComponent("clause1_r\(rate).wav", isDirectory: false)
            let rawResult = try await synthesizeRaw16kHzMonoInt16Samples(
                id: "t2_clause1_r\(rate)",
                text: t2Clause1Text,
                localeIdentifier: "ja_JP",
                scratchWAVURL: clause1TempURL,
                preferredSayVoice: jaVoice,
                wordsPerMinute: rate
            )
            usedVoice = rawResult.voiceUsed
            let trimmed = trimTrailingSilenceBelowMinus50DBFS(
                samples: rawResult.samples,
                tailMarginFrames: 384 // 24 ms natural vowel decay guard at 16 kHz
            )
            trimmedClause1Samples = trimmed
            let durationMs = Int((Double(trimmed.count) / 16.0).rounded())
            if durationMs >= minimumT2Clause1TrimmedDurationMs && (durationMs + t2PreviewWindowSlackMs) >= minimumT2PreviewCeilingMs {
                break
            }
        }

        let clause1FrameCount = trimmedClause1Samples.count
        let clause1EndOffsetMs = Int((Double(clause1FrameCount) / 16.0).rounded())
        guard (clause1EndOffsetMs + t2PreviewWindowSlackMs) >= minimumT2PreviewCeilingMs else {
            throw M3SpeechCorpusError.clause1DurationBelowLookaheadFloor(
                clause1EndOffsetMs: clause1EndOffsetMs,
                requiredCeilingFloorMs: minimumT2PreviewCeilingMs
            )
        }

        let clause2TempURL = tempDir.appendingPathComponent("clause2_r180.wav", isDirectory: false)
        let rawClause2 = try await synthesizeRaw16kHzMonoInt16Samples(
            id: "t2_clause2_r180",
            text: t2Clause2Text,
            localeIdentifier: "ja_JP",
            scratchWAVURL: clause2TempURL,
            preferredSayVoice: jaVoice,
            wordsPerMinute: 180
        )
        let trimmedClause2Leading = trimLeadingSilenceBelowMinus50DBFS(
            samples: rawClause2.samples,
            leadMarginFrames: 240 // 15 ms onset guard at 16 kHz
        )
        let trimmedClause2 = trimTrailingSilenceBelowMinus50DBFS(
            samples: trimmedClause2Leading,
            tailMarginFrames: 1_280 // 80 ms trailing tail at 16 kHz
        )

        var splicedSamples: [Int16] = []
        splicedSamples.reserveCapacity(clause1FrameCount + t2InterClausePauseFrames16kHz + trimmedClause2.count)
        splicedSamples.append(contentsOf: trimmedClause1Samples)
        splicedSamples.append(contentsOf: repeatElement(Int16(0), count: t2InterClausePauseFrames16kHz))
        splicedSamples.append(contentsOf: trimmedClause2)

        let outputURL = directoryURL.standardizedFileURL.appendingPathComponent(fileName, isDirectory: false)
        try writeCanonicalLEI16Mono16kHzWAV(samples: splicedSamples, to: outputURL)
        let verified = try inspectAndVerify16kHzMonoWAV(at: outputURL)

        return M3SynthesizedUtterance(
            id: "t2_two_clause_negation",
            localeIdentifier: "ja_JP",
            expectedText: "テストメモを開いて、やっぱり削除しないでタイトルだけ完了に変えて",
            wavFileURL: outputURL,
            voiceUsed: usedVoice ?? rawClause2.voiceUsed,
            sampleRateHz: verified.sampleRateHz,
            channelCount: verified.channelCount,
            totalFrameCount: verified.totalFrameCount,
            durationMs: verified.durationMs,
            clause1EndOffsetMs: clause1EndOffsetMs,
            requiredMarkerGroups: [["やっぱり"], ["削除しない"]]
        )
    }

    /// Inspects an existing WAV file via `AVAudioFile` and asserts `16,000 Hz`, `1`-channel, `frameLength > 0`.
    public static func inspectAndVerify16kHzMonoWAV(
        at wavURL: URL
    ) throws -> (sampleRateHz: Double, channelCount: Int, totalFrameCount: Int, durationMs: Double) {
        let audioFile = try AVAudioFile(forReading: wavURL)
        let fileFormat = audioFile.fileFormat
        let sampleRate = fileFormat.sampleRate
        let channels = fileFormat.channelCount
        let frameCount = audioFile.length

        guard abs(sampleRate - canonicalSampleRateHz) < 0.5,
              channels == 1,
              frameCount > 0 else {
            throw M3SpeechCorpusError.invalidWAVFormat(
                fileName: wavURL.lastPathComponent,
                sampleRateHz: sampleRate,
                channelCount: channels,
                frameCount: frameCount
            )
        }
        let durationMs = (Double(frameCount) / sampleRate) * 1_000.0
        return (sampleRate, Int(channels), Int(frameCount), durationMs)
    }

    // MARK: - Internal Synthesis, Silence Trimming & RIFF Writer

    private static func synthesizeSingleUtteranceWAV(
        id: String,
        text: String,
        localeIdentifier: String,
        outputWAVURL: URL,
        preferredSayVoice: String?,
        wordsPerMinute: Int,
        requiredMarkerGroups: [[String]]
    ) async throws -> M3SynthesizedUtterance {
        let raw = try await synthesizeRaw16kHzMonoInt16Samples(
            id: id,
            text: text,
            localeIdentifier: localeIdentifier,
            scratchWAVURL: outputWAVURL,
            preferredSayVoice: preferredSayVoice,
            wordsPerMinute: wordsPerMinute
        )
        // Ensure exact canonical LEI16@16000 mono WAV container & 0600 permissions on disk.
        try writeCanonicalLEI16Mono16kHzWAV(samples: raw.samples, to: outputWAVURL)
        let verified = try inspectAndVerify16kHzMonoWAV(at: outputWAVURL)

        return M3SynthesizedUtterance(
            id: id,
            localeIdentifier: localeIdentifier,
            expectedText: text,
            wavFileURL: outputWAVURL,
            voiceUsed: raw.voiceUsed,
            sampleRateHz: verified.sampleRateHz,
            channelCount: verified.channelCount,
            totalFrameCount: verified.totalFrameCount,
            durationMs: verified.durationMs,
            clause1EndOffsetMs: nil,
            requiredMarkerGroups: requiredMarkerGroups
        )
    }

    private static func synthesizeRaw16kHzMonoInt16Samples(
        id: String,
        text: String,
        localeIdentifier: String,
        scratchWAVURL: URL,
        preferredSayVoice: String?,
        wordsPerMinute: Int
    ) async throws -> (samples: [Int16], voiceUsed: String) {
        let sayPath = "/usr/bin/say"
        if let voice = preferredSayVoice, FileManager.default.isExecutableFile(atPath: sayPath) {
            let sayArgs = [
                "-v", voice,
                "-r", "\(max(80, wordsPerMinute))",
                "-o", scratchWAVURL.path,
                "--data-format=LEI16@16000",
                text
            ]
            let capture = await EvalSubprocessRunner.capture(
                executableURL: URL(fileURLWithPath: sayPath),
                arguments: sayArgs,
                timeoutSeconds: 20.0
            )
            if capture.terminationStatus == 0,
               !capture.timedOut,
               FileManager.default.fileExists(atPath: scratchWAVURL.path),
               let loaded = try? readMono16kHzInt16Samples(from: scratchWAVURL),
               !loaded.isEmpty {
                return (loaded, voice)
            }
        }

        // In-process AVSpeechSynthesizer.write(_:toBufferCallback:) + AVAudioConverter fallback.
        let fallback = try await synthesizeInProcess16kHzMonoInt16Samples(
            id: id,
            text: text,
            localeIdentifier: localeIdentifier,
            wordsPerMinute: wordsPerMinute
        )
        return fallback
    }

    private static func resolveLocalSayVoice(forLocaleIdentifier localeIdentifier: String) async throws -> String? {
        let sayPath = "/usr/bin/say"
        guard FileManager.default.isExecutableFile(atPath: sayPath) else {
            return nil
        }
        let capture = await EvalSubprocessRunner.capture(
            executableURL: URL(fileURLWithPath: sayPath),
            arguments: ["-v", "?"],
            timeoutSeconds: 10.0
        )
        guard capture.terminationStatus == 0, !capture.timedOut else {
            return nil
        }

        let isEnglish = localeIdentifier.lowercased().hasPrefix("en")
        let targetLangPrefix = isEnglish ? "en" : "ja"
        let preferredNames = isEnglish ? ["Samantha", "Alex"] : ["Kyoko", "Otoya"]

        var matchingVoices: [String] = []
        for rawLine in capture.stdoutString.split(whereSeparator: \.isNewline) {
            let beforeComment = rawLine.split(separator: "#", maxSplits: 1).first ?? Substring()
            let trimmed = beforeComment.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let splitIdx = trimmed.lastIndex(where: \.isWhitespace) else {
                continue
            }
            let localeToken = trimmed[trimmed.index(after: splitIdx)...]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let voiceName = trimmed[..<splitIdx].trimmingCharacters(in: .whitespaces)
            guard !voiceName.isEmpty else { continue }

            if isEnglish {
                if localeToken == "en_us" || localeToken == "en-us" {
                    matchingVoices.append(voiceName)
                }
            } else if localeToken == targetLangPrefix
                || localeToken.hasPrefix("\(targetLangPrefix)_")
                || localeToken.hasPrefix("\(targetLangPrefix)-") {
                matchingVoices.append(voiceName)
            }
        }

        guard !matchingVoices.isEmpty else {
            return nil
        }

        for preferred in preferredNames {
            if let exact = matchingVoices.first(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return exact
            }
            if let prefixed = matchingVoices.first(where: { matchesPreferredVoice($0, preferred: preferred) }) {
                return prefixed
            }
        }

        if let nonNovelty = matchingVoices.first(where: {
            !excludedNoveltyVoiceBaseNames.contains(extractVoiceBaseName($0).lowercased())
        }) {
            return nonNovelty
        }
        return matchingVoices.first
    }

    private static func extractVoiceBaseName(_ voiceName: String) -> String {
        voiceName
            .split(separator: "(", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? voiceName
    }

    private static func matchesPreferredVoice(_ voiceName: String, preferred: String) -> Bool {
        if voiceName.caseInsensitiveCompare(preferred) == .orderedSame {
            return true
        }
        let base = extractVoiceBaseName(voiceName)
        if base.caseInsensitiveCompare(preferred) == .orderedSame {
            return true
        }
        let lower = voiceName.lowercased()
        let lowerPref = preferred.lowercased()
        return lower.hasPrefix(lowerPref + " ") || lower.hasPrefix(lowerPref + "(")
    }

    private static func synthesizeInProcess16kHzMonoInt16Samples(
        id: String,
        text: String,
        localeIdentifier: String,
        wordsPerMinute: Int
    ) async throws -> (samples: [Int16], voiceUsed: String) {
        let isEnglish = localeIdentifier.lowercased().hasPrefix("en")
        let bcp47 = isEnglish ? "en-US" : "ja-JP"
        let preferredNames = isEnglish ? ["Samantha", "Alex"] : ["Kyoko", "Otoya"]

        let allVoices = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            let lang = voice.language.lowercased()
            let base = extractVoiceBaseName(voice.name).lowercased()
            guard !excludedNoveltyVoiceBaseNames.contains(base) else { return false }
            return isEnglish ? lang.hasPrefix("en") : lang.hasPrefix("ja")
        }

        var chosenVoice: AVSpeechSynthesisVoice?
        for pref in preferredNames {
            if let match = allVoices.first(where: { matchesPreferredVoice($0.name, preferred: pref) }) {
                chosenVoice = match
                break
            }
        }
        if chosenVoice == nil {
            chosenVoice = allVoices.first ?? AVSpeechSynthesisVoice(language: bcp47)
        }
        guard let resolvedVoice = chosenVoice else {
            throw M3SpeechCorpusError.voiceUnavailable(
                localeIdentifier: localeIdentifier,
                detail: "No local AVSpeechSynthesisVoice found for \(bcp47)"
            )
        }
        let resolvedVoiceName = resolvedVoice.name
        let resolvedVoiceIdentifier = resolvedVoice.identifier

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: canonicalSampleRateHz,
            channels: 1,
            interleaved: true
        ) else {
            throw M3SpeechCorpusError.synthesisFailed(utteranceID: id, detail: "Could not create 16kHz Int16 AVAudioFormat")
        }

        let normalizedRate = min(max(Float(wordsPerMinute) / 350.0, 0.25), 0.65)

        struct BufferCollectorState: Sendable {
            var samples: [Int16] = []
            var resumed: Bool = false
        }
        final class InProcessSynthesizerBox: @unchecked Sendable {
            var synthesizer: AVSpeechSynthesizer?
        }
        let collector = OSAllocatedUnfairLock(initialState: BufferCollectorState())
        let synthBox = InProcessSynthesizerBox()

        let collectedSamples: [Int16] = try await withCheckedThrowingContinuation { continuation in
            let synthesizer = AVSpeechSynthesizer()
            synthBox.synthesizer = synthesizer
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(identifier: resolvedVoiceIdentifier) ?? AVSpeechSynthesisVoice(language: bcp47)
            utterance.rate = normalizedRate

            synthesizer.write(utterance) { rawBuffer in
                guard let pcmBuffer = rawBuffer as? AVAudioPCMBuffer else {
                    return
                }
                if pcmBuffer.frameLength == 0 {
                    let finalSamples: [Int16]? = collector.withLock { state in
                        guard !state.resumed else { return nil }
                        state.resumed = true
                        return state.samples
                    }
                    synthBox.synthesizer = nil
                    if let finalSamples {
                        continuation.resume(returning: finalSamples)
                    }
                    return
                }

                if let converted = try? convertPCMBufferTo16kHzMonoInt16(pcmBuffer, targetFormat: targetFormat),
                   !converted.isEmpty {
                    collector.withLock { state in
                        if !state.resumed {
                            state.samples.append(contentsOf: converted)
                        }
                    }
                }
            }
        }

        guard !collectedSamples.isEmpty else {
            throw M3SpeechCorpusError.synthesisFailed(
                utteranceID: id,
                detail: "AVSpeechSynthesizer.write produced 0 PCM frames"
            )
        }
        return (collectedSamples, resolvedVoiceName)
    }

    private static func convertPCMBufferTo16kHzMonoInt16(
        _ sourceBuffer: AVAudioPCMBuffer,
        targetFormat: AVAudioFormat
    ) throws -> [Int16] {
        let sourceFormat = sourceBuffer.format
        if abs(sourceFormat.sampleRate - canonicalSampleRateHz) < 0.5,
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatInt16,
           let ptr = sourceBuffer.int16ChannelData?[0] {
            let count = Int(sourceBuffer.frameLength)
            return Array(UnsafeBufferPointer(start: ptr, count: count))
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw M3SpeechCorpusError.ioFailure("AVAudioConverter unavailable from \(sourceFormat) to 16kHz mono Int16")
        }

        let ratio = canonicalSampleRateHz / max(sourceFormat.sampleRate, 1.0)
        let outCapacity = AVAudioFrameCount(max(64, Int(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64))
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return []
        }

        final class SingleShotBox: @unchecked Sendable {
            var supplied = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = SingleShotBox(sourceBuffer)
        var convError: NSError?
        _ = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if box.supplied {
                outStatus.pointee = .endOfStream
                return nil
            }
            box.supplied = true
            outStatus.pointee = .haveData
            return box.buffer
        }
        if let convError {
            throw convError
        }
        guard outBuffer.frameLength > 0, let int16Ptr = outBuffer.int16ChannelData?[0] else {
            return []
        }
        return Array(UnsafeBufferPointer(start: int16Ptr, count: Int(outBuffer.frameLength)))
    }

    private static func readMono16kHzInt16Samples(from wavURL: URL) throws -> [Int16] {
        let audioFile = try AVAudioFile(
            forReading: wavURL,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        let format = audioFile.processingFormat
        let totalFrames = AVAudioFrameCount(max(0, audioFile.length))
        guard totalFrames > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
            return []
        }
        try audioFile.read(into: pcmBuffer, frameCount: totalFrames)
        guard pcmBuffer.frameLength > 0 else { return [] }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: canonicalSampleRateHz,
            channels: 1,
            interleaved: true
        ) else {
            return []
        }
        return try convertPCMBufferTo16kHzMonoInt16(pcmBuffer, targetFormat: targetFormat)
    }

    /// `-50 dBFS` threshold in 16-bit signed linear PCM (`32767 * 10^(-50 / 20) ≈ 103.6 -> 104`).
    private static let minus50DBFSAmplitudeInt16: Int = 104

    private static func trimTrailingSilenceBelowMinus50DBFS(
        samples: [Int16],
        tailMarginFrames: Int
    ) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        var lastActiveIndex: Int?
        for idx in stride(from: samples.count - 1, through: 0, by: -1) {
            let amp = abs(Int(samples[idx]))
            if amp > minus50DBFSAmplitudeInt16 {
                lastActiveIndex = idx
                break
            }
        }
        guard let lastActive = lastActiveIndex else {
            return samples
        }
        let endCount = min(samples.count, lastActive + 1 + max(0, tailMarginFrames))
        return Array(samples.prefix(endCount))
    }

    private static func trimLeadingSilenceBelowMinus50DBFS(
        samples: [Int16],
        leadMarginFrames: Int
    ) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        var firstActiveIndex: Int?
        for (idx, sample) in samples.enumerated() {
            if abs(Int(sample)) > minus50DBFSAmplitudeInt16 {
                firstActiveIndex = idx
                break
            }
        }
        guard let firstActive = firstActiveIndex else {
            return samples
        }
        let startIndex = max(0, firstActive - max(0, leadMarginFrames))
        return Array(samples.dropFirst(startIndex))
    }

    /// Writes a canonical 44-byte RIFF/WAVE header + little-endian 16-bit mono `16,000 Hz` PCM body atomically (`0600`).
    public static func writeCanonicalLEI16Mono16kHzWAV(samples: [Int16], to fileURL: URL) throws {
        let numChannels: UInt16 = 1
        let sampleRate: UInt32 = UInt32(canonicalSampleRateInt)
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let pcmByteCount = samples.count * MemoryLayout<Int16>.size
        guard pcmByteCount <= Int(UInt32.max - 36) else {
            throw M3SpeechCorpusError.ioFailure("WAV payload exceeds 32-bit RIFF chunk limit")
        }
        let dataChunkSize = UInt32(pcmByteCount)
        let riffChunkSize = UInt32(36) + dataChunkSize

        var data = Data(capacity: 44 + pcmByteCount)
        func appendASCII(_ str: String) {
            data.append(contentsOf: str.utf8)
        }
        func appendUInt16LE(_ val: UInt16) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt32LE(_ val: UInt32) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendUInt32LE(riffChunkSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32LE(16) // PCM fmt chunk size
        appendUInt16LE(1)  // AudioFormat = 1 (Linear PCM)
        appendUInt16LE(numChannels)
        appendUInt32LE(sampleRate)
        appendUInt32LE(byteRate)
        appendUInt16LE(blockAlign)
        appendUInt16LE(bitsPerSample)
        appendASCII("data")
        appendUInt32LE(dataChunkSize)

        for sample in samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        try ensureStrict0700Directory(at: fileURL.deletingLastPathComponent())
        try data.write(to: fileURL, options: .atomic)
        _ = Darwin.chmod(fileURL.path, mode_t(0o600))
    }

    private static func ensureStrict0700Directory(at dirURL: URL) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw M3SpeechCorpusError.ioFailure("Target path exists and is not a directory")
            }
            return
        }
        try FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
    }
}
