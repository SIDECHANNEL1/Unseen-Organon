import Foundation

struct ProbeReport: Codable, Sendable {
    var schemaVersion: String
    var generatedAt: String
    var host: HostReport
    var foundationModels: FoundationModelsReport
    var speech: SpeechReport
    var vision: VisionReport
    var skippedItems: [SkippedItem]
}

struct SkippedItem: Codable, Sendable {
    var section: String
    var item: String
    var status: String
    var reason: String
}

// MARK: - Host

struct HostReport: Codable, Sendable {
    var productName: String
    var osVersion: String
    var osBuild: String
    var swVersRaw: String
    var architecture: String
    var hwModel: String
    var chip: String
    var logicalCores: Int
    var memoryBytes: UInt64
    var freeDiskBytes: Int64
    var currentLocale: String
    var preferredLanguages: [String]
}

// MARK: - Foundation Models

struct FoundationModelsCapabilitiesReport: Codable, Sendable {
    var vision: Bool
    var guidedGeneration: Bool
    var reasoning: Bool
    var toolCalling: Bool
}

struct TextTokenCountEntry: Codable, Sendable {
    var label: String
    var status: String
    var characterCount: Int
    var tokenCount: Int?
    var latencyMs: Double?
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case label
        case status
        case characterCount
        case tokenCount
        case latencyMs
        case reason
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(label, forKey: .label)
        try c.encode(status, forKey: .status)
        try c.encode(characterCount, forKey: .characterCount)
        try c.encode(tokenCount, forKey: .tokenCount)
        try c.encode(latencyMs, forKey: .latencyMs)
        try c.encode(reason, forKey: .reason)
    }
}

struct ImageTokenCountEntry: Codable, Sendable {
    var dimensionPx: Int
    var status: String
    var baselineTextTokens: Int?
    var totalPromptTokens: Int?
    var imageTokenDelta: Int?
    var latencyMs: Double?
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case dimensionPx
        case status
        case baselineTextTokens
        case totalPromptTokens
        case imageTokenDelta
        case latencyMs
        case reason
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dimensionPx, forKey: .dimensionPx)
        try c.encode(status, forKey: .status)
        try c.encode(baselineTextTokens, forKey: .baselineTextTokens)
        try c.encode(totalPromptTokens, forKey: .totalPromptTokens)
        try c.encode(imageTokenDelta, forKey: .imageTokenDelta)
        try c.encode(latencyMs, forKey: .latencyMs)
        try c.encode(reason, forKey: .reason)
    }
}

struct FMGenerationProbeEntry: Codable, Sendable {
    var status: String
    var ttftMs: Double?
    var wallTimeMs: Double?
    var outputText: String?
    var inputTokenCount: Int?
    var outputTokenCount: Int?
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case status
        case ttftMs
        case wallTimeMs
        case outputText
        case inputTokenCount
        case outputTokenCount
        case reason
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(status, forKey: .status)
        try c.encode(ttftMs, forKey: .ttftMs)
        try c.encode(wallTimeMs, forKey: .wallTimeMs)
        try c.encode(outputText, forKey: .outputText)
        try c.encode(inputTokenCount, forKey: .inputTokenCount)
        try c.encode(outputTokenCount, forKey: .outputTokenCount)
        try c.encode(reason, forKey: .reason)
    }
}

struct FMModelProbeReport: Codable, Sendable {
    var status: String
    var reason: String?
    var contextSize: Int?
    var textTokenCounts: [TextTokenCountEntry]
    var imageTokenCounts: [ImageTokenCountEntry]
    var generation: FMGenerationProbeEntry

    enum CodingKeys: String, CodingKey {
        case status
        case reason
        case contextSize
        case textTokenCounts
        case imageTokenCounts
        case generation
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(status, forKey: .status)
        try c.encode(reason, forKey: .reason)
        try c.encode(contextSize, forKey: .contextSize)
        try c.encode(textTokenCounts, forKey: .textTokenCounts)
        try c.encode(imageTokenCounts, forKey: .imageTokenCounts)
        try c.encode(generation, forKey: .generation)
    }
}

struct FoundationModelsReport: Codable, Sendable {
    var availability: String
    var isAvailable: Bool
    var unavailableReason: String?
    var contextSize: Int
    var normalizedContextSize: Int?
    var variant: String
    var capabilities: FoundationModelsCapabilitiesReport
    var supportsJaJP: Bool
    var supportsEnUS: Bool
    var supportsCurrentLocale: Bool
    var supportedLanguages: [String]
    var fmLicenseStatus: String
    var fmLicenseExitCode: Int32
    var fmModelsOutput: String
    var fmModelsExitCode: Int32
    var modelProbe: FMModelProbeReport

    enum CodingKeys: String, CodingKey {
        case availability
        case isAvailable
        case unavailableReason
        case contextSize
        case normalizedContextSize
        case variant
        case capabilities
        case supportsJaJP
        case supportsEnUS
        case supportsCurrentLocale
        case supportedLanguages
        case fmLicenseStatus
        case fmLicenseExitCode
        case fmModelsOutput
        case fmModelsExitCode
        case modelProbe
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(availability, forKey: .availability)
        try c.encode(isAvailable, forKey: .isAvailable)
        try c.encode(unavailableReason, forKey: .unavailableReason)
        try c.encode(contextSize, forKey: .contextSize)
        try c.encode(normalizedContextSize, forKey: .normalizedContextSize)
        try c.encode(variant, forKey: .variant)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(supportsJaJP, forKey: .supportsJaJP)
        try c.encode(supportsEnUS, forKey: .supportsEnUS)
        try c.encode(supportsCurrentLocale, forKey: .supportsCurrentLocale)
        try c.encode(supportedLanguages, forKey: .supportedLanguages)
        try c.encode(fmLicenseStatus, forKey: .fmLicenseStatus)
        try c.encode(fmLicenseExitCode, forKey: .fmLicenseExitCode)
        try c.encode(fmModelsOutput, forKey: .fmModelsOutput)
        try c.encode(fmModelsExitCode, forKey: .fmModelsExitCode)
        try c.encode(modelProbe, forKey: .modelProbe)
    }
}

// MARK: - Speech

struct SpeechLocaleInstallEntry: Codable, Sendable {
    var locale: String
    var resolvedLocale: String
    var statusBefore: String
    var requestCreated: Bool
    var outcome: String
    var statusAfter: String
    var durationMs: Double
    var error: String?

    enum CodingKeys: String, CodingKey {
        case locale
        case resolvedLocale
        case statusBefore
        case requestCreated
        case outcome
        case statusAfter
        case durationMs
        case error
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(locale, forKey: .locale)
        try c.encode(resolvedLocale, forKey: .resolvedLocale)
        try c.encode(statusBefore, forKey: .statusBefore)
        try c.encode(requestCreated, forKey: .requestCreated)
        try c.encode(outcome, forKey: .outcome)
        try c.encode(statusAfter, forKey: .statusAfter)
        try c.encode(durationMs, forKey: .durationMs)
        try c.encode(error, forKey: .error)
    }
}

struct SpeechAssetInstallReport: Codable, Sendable {
    var status: String
    var locales: [SpeechLocaleInstallEntry]
}

struct SpeechBenchmarkReport: Codable, Sendable {
    var status: String
    var firstPartialMs: Double?
    var finalMs: Double?
    var postAudioEndFinalMs: Double?
    var prepareMs: Double?
    var audioDurationMs: Double?
    var voiceUsed: String?
    var expectedText: String?
    var transcript: String?
    var volatileResultCount: Int
    var finalResultCount: Int
    var reason: String?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case status
        case firstPartialMs
        case finalMs
        case postAudioEndFinalMs
        case prepareMs
        case audioDurationMs
        case voiceUsed
        case expectedText
        case transcript
        case volatileResultCount
        case finalResultCount
        case reason
        case error
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(status, forKey: .status)
        try c.encode(firstPartialMs, forKey: .firstPartialMs)
        try c.encode(finalMs, forKey: .finalMs)
        try c.encode(postAudioEndFinalMs, forKey: .postAudioEndFinalMs)
        try c.encode(prepareMs, forKey: .prepareMs)
        try c.encode(audioDurationMs, forKey: .audioDurationMs)
        try c.encode(voiceUsed, forKey: .voiceUsed)
        try c.encode(expectedText, forKey: .expectedText)
        try c.encode(transcript, forKey: .transcript)
        try c.encode(volatileResultCount, forKey: .volatileResultCount)
        try c.encode(finalResultCount, forKey: .finalResultCount)
        try c.encode(reason, forKey: .reason)
        try c.encode(error, forKey: .error)
    }
}

struct SpeechReport: Codable, Sendable {
    var isAvailable: Bool
    var supportedLocales: [String]
    var installedLocales: [String]
    var jaJPStatus: String
    var enUSStatus: String
    /// Encoded only when `--install-speech-assets` was passed.
    var assetInstall: SpeechAssetInstallReport?
    var benchmark: SpeechBenchmarkReport
}

// MARK: - Vision OCR Pilot

struct OCRPilotCaseResult: Codable, Sendable {
    var id: String
    var fontSizePt: Int
    var scale: Int
    var background: String
    var imageWidthPx: Int
    var imageHeightPx: Int
    var latencyMs: Double
    var expectedText: String
    var recognizedText: String
    var normalizedRecall: Double
    var observationCount: Int
    var error: String?

    enum CodingKeys: String, CodingKey {
        case id
        case fontSizePt
        case scale
        case background
        case imageWidthPx
        case imageHeightPx
        case latencyMs
        case expectedText
        case recognizedText
        case normalizedRecall
        case observationCount
        case error
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(fontSizePt, forKey: .fontSizePt)
        try c.encode(scale, forKey: .scale)
        try c.encode(background, forKey: .background)
        try c.encode(imageWidthPx, forKey: .imageWidthPx)
        try c.encode(imageHeightPx, forKey: .imageHeightPx)
        try c.encode(latencyMs, forKey: .latencyMs)
        try c.encode(expectedText, forKey: .expectedText)
        try c.encode(recognizedText, forKey: .recognizedText)
        try c.encode(normalizedRecall, forKey: .normalizedRecall)
        try c.encode(observationCount, forKey: .observationCount)
        try c.encode(error, forKey: .error)
    }
}

struct OCRPilotSummary: Codable, Sendable {
    var caseCount: Int
    var completedCount: Int
    var warmupLatencyMs: Double?
    var meanRecall: Double
    var minRecall: Double
    var meanRecall1x12pt: Double
    var meanRecall1x16pt: Double
    var meanRecall2x: Double
    var p50LatencyMs: Double
    var p95LatencyMs: Double
    var meanLatencyMs: Double
    var passesM8bRecallGateAllCases: Bool
    var t7FallbackRecommended: Bool
}

struct VisionOCRPilotReport: Codable, Sendable {
    var status: String
    var reason: String?
    var recognitionLevel: String
    var recognitionLanguages: [String]
    var usesLanguageCorrection: Bool
    var cases: [OCRPilotCaseResult]
    var summary: OCRPilotSummary?

    enum CodingKeys: String, CodingKey {
        case status
        case reason
        case recognitionLevel
        case recognitionLanguages
        case usesLanguageCorrection
        case cases
        case summary
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(status, forKey: .status)
        try c.encode(reason, forKey: .reason)
        try c.encode(recognitionLevel, forKey: .recognitionLevel)
        try c.encode(recognitionLanguages, forKey: .recognitionLanguages)
        try c.encode(usesLanguageCorrection, forKey: .usesLanguageCorrection)
        try c.encode(cases, forKey: .cases)
        try c.encode(summary, forKey: .summary)
    }
}

struct VisionReport: Codable, Sendable {
    var ocrPilot: VisionOCRPilotReport
}
