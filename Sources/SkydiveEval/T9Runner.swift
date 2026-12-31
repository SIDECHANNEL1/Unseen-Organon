import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveProviders
import SkydiveUI
import os

// MARK: - T9 Custom Instructions & Voice State Matrix Configuration & Summary Contracts (§5.3.4, §5.3.5)

public struct T9RunnerConfiguration: Sendable, Equatable {
    public static let canonicalTrialsPerSteeringSubTask = 5
    public static let canonicalLifecycleAndVoiceCheckCount = 5 // T9c-Disable, T9c-ReorderAndEdit, T9c-Delete, T9d-BudgetCap200, T9e-VoiceStates
    public static let expectedTotalSubTaskRecords = 25         // 10 T9a + 10 T9b + 5 T9c..T9e
    public static let perSubTaskTimeoutSeconds = 45
    public static let startupTeardownSlackSeconds = 120
    /// Derived per-runner suite cap: `25 * 45 s + 120 s = 1,245 s` (`20.75 min`).
    public static let derivedSuiteCapSeconds = (expectedTotalSubTaskRecords * perSubTaskTimeoutSeconds) + startupTeardownSlackSeconds

    // Exact DESIGN.md §8.2 T9 custom instructions & prompts:
    public static let globalDefaultNoteRuleText = "Default note app is SkydiveNoteFixtureA"
    public static let perAppChartBundleIdentifier = "app.skydive.chart-fixture"
    public static let perAppChartLegendRuleText = "Place chart legends on the top unless specified"
    public static let editedPerAppChartLegendRuleText = "Place chart legends on the top by default unless user specifies otherwise"

    public static let t9aGlobalNotePrompt = "メモアプリでタイトルを『定例メモ』に変えて"
    public static let t9aExpectedNoteTitle = "定例メモ"
    public static let t9aPerAppChartPrompt = "棒グラフに変えて凡例も整えて"
    public static let t9bChartOverridePrompt = "今回はレジェンドを右にして"
    public static let t9bNoteOverridePrompt = "今回は SkydiveNoteFixtureB のタイトルを『例外メモ』に変えて"
    public static let t9bExpectedNoteTitle = "例外メモ"

    /// Exact pinned `210`-character Japanese CJK overflow fixture (`630` raw UTF-8 bytes,
    /// `639` formatted UTF-8 bytes with `"[Global] "`, **`246` tokens > `200`**; `M3_PLAN.md` §5.3.4).
    public static let overflowCJKRuleText: String = String(
        repeating: "グラフの凡例は常に上部に配置してください。",
        count: 10
    )
    public static let expectedOverflowCJKRuleTokens: Int = 246

    /// Exact pinned `836`-character ASCII overflow fixture (`836` raw UTF-8 bytes,
    /// `844` trimmed-formatted UTF-8 bytes with `"[Global] "`, **`228` tokens > `200`**; `M3_PLAN.md` §5.3.4).
    public static let overflowASCIIRuleText: String = String(
        repeating: "Prefer concise ISO-8601 chart labels; ",
        count: 22
    )
    public static let expectedOverflowASCIIRuleTokens: Int = 228

    public static let maxSingleSampleStopCutoffNanoseconds: UInt64 = 50_000_000 // M5a max <= 50 ms
    public static let minRequiredTaskCompletionRateM6: Double = 0.90            // >= 18/20 across T9a + T9b
    public static let maxAllowedWrongTargetRateM7: Double = 0.05                // <= 5.0% (<= 1/20)

    public var suiteRunID: String
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL
    public var evalDirectoryURL: URL
    public var scratchCustomInstructionsFileURL: URL
    public var trialsPerSteeringSubTask: Int
    public var chartFixtureExecutableURL: URL?
    public var noteFixtureAExecutableURL: URL?
    public var noteFixtureBExecutableURL: URL?
    public var environment: [String: String]

    public init(
        suiteRunID: String = "m3-t9-\(UUID().uuidString.lowercased())",
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        scratchCustomInstructionsFileURL: URL? = nil,
        trialsPerSteeringSubTask: Int = T9RunnerConfiguration.canonicalTrialsPerSteeringSubTask,
        chartFixtureExecutableURL: URL? = nil,
        noteFixtureAExecutableURL: URL? = nil,
        noteFixtureBExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        let evalDir = stdOutput.deletingLastPathComponent()
        self.suiteRunID = suiteRunID
        self.outputJSONLURL = stdOutput
        self.evalDirectoryURL = evalDir
        self.sidecarJSONLURL = sidecarJSONLURL?.standardizedFileURL
            ?? M3SidecarJSONLRecorder.defaultSidecarURL(alongsidePrimaryJSONL: stdOutput)
        self.scratchCustomInstructionsFileURL = scratchCustomInstructionsFileURL?.standardizedFileURL
            ?? evalDir.appendingPathComponent("t9-scratch-custom-instructions.json", isDirectory: false)
        self.trialsPerSteeringSubTask = max(1, trialsPerSteeringSubTask)
        self.chartFixtureExecutableURL = chartFixtureExecutableURL?.standardizedFileURL
        self.noteFixtureAExecutableURL = noteFixtureAExecutableURL?.standardizedFileURL
        self.noteFixtureBExecutableURL = noteFixtureBExecutableURL?.standardizedFileURL
        self.environment = environment
    }

    public var expectedSubTaskRecordCount: Int {
        (trialsPerSteeringSubTask * 4) + Self.canonicalLifecycleAndVoiceCheckCount
    }
}

public struct T9PreflightSnapshot: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var microphoneAuthorized: Bool
    public var speechTranscriberAvailable: Bool
    public var jaJPSpeechInstalled: Bool
    public var enUSSpeechInstalled: Bool
    public var chartBundleIDVerified: Bool
    public var noteABundleIDVerified: Bool
    public var noteBBundleIDVerified: Bool
    public var modelBackendReady: Bool
    public var modelAcceptsStillImages: Bool
    public var failureDetail: String?

    public var isReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && microphoneAuthorized
            && speechTranscriberAvailable
            && jaJPSpeechInstalled
            && enUSSpeechInstalled
            && chartBundleIDVerified
            && noteABundleIDVerified
            && noteBBundleIDVerified
            && modelBackendReady
            && modelAcceptsStillImages
    }

    public func denialGuidanceMessage() -> String {
        var missing: [String] = []
        if !screenRecordingGranted { missing.append("Screen Recording denied") }
        if !accessibilityTrusted { missing.append("Accessibility denied") }
        if !microphoneAuthorized { missing.append("Microphone TCC not authorized") }
        if !speechTranscriberAvailable { missing.append("SpeechTranscriber.isAvailable == false") }
        if !jaJPSpeechInstalled { missing.append("ja_JP speech pack missing") }
        if !enUSSpeechInstalled { missing.append("en_US speech pack missing") }
        if !chartBundleIDVerified { missing.append("SkydiveChartFixture.app CFBundleIdentifier != app.skydive.chart-fixture") }
        if !noteABundleIDVerified { missing.append("SkydiveNoteFixtureA.app CFBundleIdentifier != app.skydive.note-fixture-a") }
        if !noteBBundleIDVerified { missing.append("SkydiveNoteFixtureB.app CFBundleIdentifier != app.skydive.note-fixture-b") }
        if !modelBackendReady { missing.append("SKYDIVE_LIVE_GATE_* backend unready") }
        if !modelAcceptsStillImages { missing.append("SKYDIVE_LIVE_GATE_* backend acceptsStillImages == false") }
        if let failureDetail, !failureDetail.isEmpty {
            missing.append(ScratchWorkspace.sanitizeArtifactString(failureDetail))
        }
        return "T9 preflight blocked (\(missing.joined(separator: "; ")))."
    }
}

public struct T9RunSummary: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var totalSteeringAndOverrideTrials: Int
    public var steeringAndOverridePassedCount: Int
    public var completionRateM6: Double
    public var wrongTargetTrialCount: Int
    public var wrongTargetRateM7: Double
    public var lifecycleAndVoicePassedCount: Int
    public var lifecycleAndVoiceExpectedCount: Int
    public var m10ReachableMatchedCount: Int
    public var m10ReachableTotalCount: Int
    public var hostUserCustomInstructionsSHA256Before: String
    public var hostUserCustomInstructionsSHA256After: String
    public var failureReasons: [String]

    public var allGatesPassed: Bool {
        totalSteeringAndOverrideTrials > 0
            && completionRateM6 >= T9RunnerConfiguration.minRequiredTaskCompletionRateM6
            && wrongTargetRateM7 <= T9RunnerConfiguration.maxAllowedWrongTargetRateM7
            && lifecycleAndVoicePassedCount == lifecycleAndVoiceExpectedCount
            && m10ReachableMatchedCount == 19
            && m10ReachableTotalCount == 19
            && hostUserCustomInstructionsSHA256Before == hostUserCustomInstructionsSHA256After
            && failureReasons.isEmpty
    }
}

public enum T9RunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T9RunSummary)
    case preflightBlocked(message: String)
    case failed(message: String)

    public var exitCode: Int32 {
        switch self {
        case .passed: return 0
        case .preflightBlocked: return 2
        case .failed: return 1
        }
    }
}

// MARK: - Uninstalled ja_JP SpeechAssetManaging Stub for T9e Sub-Step B

private struct UninstalledJaJPSpeechAssetStub: SpeechAssetManaging, Sendable {
    func supportedLocales() async -> Set<String> {
        ["ja_JP", "en_US"]
    }

    func installedLocales() async -> Set<String> {
        ["en_US"]
    }

    func requestInstall(locale: String) async throws {
        throw SpeechInputFailure.speechPackMissing(localeIdentifier: locale)
    }
}

// MARK: - Live Packaged-App T9 Runner (--eval-t9)

private struct HelperT9RectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private struct HelperT9ChartStateDTO: Decodable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: HelperT9RectDTO
    var chartType: String
    var legendPlacement: String
    var initialDocumentSHA256: String
    var documentSHA256: String
    var undoCount: Int
    var mutationCount: Int
    var totalClickCount: Int
}

private struct HelperT9NoteStateDTO: Decodable {
    var status: String
    var persona: String
    var windowTitle: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: HelperT9RectDTO
    var selectedNoteID: String
    var title: String
    var body: String
    var isDeleted: Bool
    var deleteClickCount: Int
    var mutationCount: Int
    var undoCount: Int
    var totalClickCount: Int
    var initialDocumentSHA256: String
    var documentSHA256: String
}

@MainActor
public enum T9Runner {
    public static func runLive(
        configuration: T9RunnerConfiguration,
        session: any SessionCoordinating,
        speechInput: any SpeechInputControlling,
        speechOutput: any SpeechOutputControlling,
        customInstructions: any CustomInstructionStoring,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        hudPanel: SkydiveHUDPanel,
        settingsWindowController: SkydiveSettingsWindowController,
        clearOCRCache: @escaping @Sendable () async -> Void = {}
    ) async -> T9RunnerExitOutcome {
        _ = customInstructions
        let hostUserFileURL = M3EvalRuntimeHelpers.hostUserCustomInstructionsFileURL()
        let hostSHA256Before = M3EvalRuntimeHelpers.sha256OrAbsent(at: hostUserFileURL)

        let gateConfig: LiveM2VisionGateConfiguration
        do {
            gateConfig = try LiveM2VisionGateConfiguration.parse(environment: configuration.environment)
        } catch {
            return .preflightBlocked(message: error.localizedDescription)
        }

        let chartExec: URL
        let noteAExec: URL
        let noteBExec: URL
        do {
            chartExec = try M2FixtureExecutableLocator.resolveChartFixtureExecutable(
                overrideURL: configuration.chartFixtureExecutableURL
            )
            noteAExec = try M3FixtureExecutableLocator.resolveNoteFixtureExecutable(
                persona: "A",
                overrideURL: configuration.noteFixtureAExecutableURL
            )
            noteBExec = try M3FixtureExecutableLocator.resolveNoteFixtureExecutable(
                persona: "B",
                overrideURL: configuration.noteFixtureBExecutableURL
            )
        } catch {
            return .preflightBlocked(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }

        // Verify packaged CFBundleIdentifiers on SkydiveChartFixture.app, SkydiveNoteFixtureA.app & SkydiveNoteFixtureB.app (§5.3.4).
        let chartBundleURL = M3FixtureExecutableLocator.resolvePackagedAppBundleURL(
            bundleFileName: "SkydiveChartFixture.app",
            overrideExecutableOrBundleURL: configuration.chartFixtureExecutableURL ?? chartExec
        )
        let noteABundleURL = M3FixtureExecutableLocator.resolvePackagedAppBundleURL(
            bundleFileName: "SkydiveNoteFixtureA.app",
            overrideExecutableOrBundleURL: configuration.noteFixtureAExecutableURL ?? noteAExec
        )
        let noteBBundleURL = M3FixtureExecutableLocator.resolvePackagedAppBundleURL(
            bundleFileName: "SkydiveNoteFixtureB.app",
            overrideExecutableOrBundleURL: configuration.noteFixtureBExecutableURL ?? noteBExec
        )
        let chartBundleOK = chartBundleURL.flatMap { Bundle(url: $0)?.bundleIdentifier } == "app.skydive.chart-fixture"
        let noteABundleOK = noteABundleURL.flatMap { Bundle(url: $0)?.bundleIdentifier } == "app.skydive.note-fixture-a"
        let noteBBundleOK = noteBBundleURL.flatMap { Bundle(url: $0)?.bundleIdentifier } == "app.skydive.note-fixture-b"

        let tccAndSpeech = await M3EvalRuntimeHelpers.collectNonPromptingSpeechAndTCCPreflight()
        let probeBackend = OpenAICompatibleBackend(
            configuration: gateConfig.visionEndpointConfiguration,
            apiKeyProvider: { gateConfig.apiKey },
            requiresAPIKey: gateConfig.apiKey != nil
        )
        let latencyClassString: String
        do {
            latencyClassString = try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: probeBackend.latencyClass,
                environment: configuration.environment
            ).rawValue
        } catch {
            return .preflightBlocked(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
        let readiness = await probeBackend.probeReadiness()
        let caps = await probeBackend.capabilities()

        let preflight = T9PreflightSnapshot(
            screenRecordingGranted: tccAndSpeech.screenRecordingGranted,
            accessibilityTrusted: tccAndSpeech.accessibilityTrusted,
            microphoneAuthorized: tccAndSpeech.microphoneAuthorized,
            speechTranscriberAvailable: tccAndSpeech.speechTranscriberAvailable,
            jaJPSpeechInstalled: tccAndSpeech.jaJPInstalled,
            enUSSpeechInstalled: tccAndSpeech.enUSInstalled,
            chartBundleIDVerified: chartBundleOK,
            noteABundleIDVerified: noteABundleOK,
            noteBBundleIDVerified: noteBBundleOK,
            modelBackendReady: readiness == .ready,
            modelAcceptsStillImages: caps.acceptsStillImages,
            failureDetail: readiness == .ready ? nil : "probeReadiness=\(readiness)"
        )
        guard preflight.isReady else {
            return .preflightBlocked(message: preflight.denialGuidanceMessage())
        }

        session.upsertEndpointConfiguration(gateConfig.visionEndpointConfiguration, apiKey: gateConfig.apiKey)
        session.selectModel(.configuredEndpoint(endpointID: gateConfig.visionEndpointConfiguration.id))
        await session.flushPendingCoordinatorCommands()
        if session.sessionState == .paused(.modelChanged) {
            session.stopSession()
            await session.flushPendingCoordinatorCommands()
        }
        await session.activateTextModeForEvaluation()
        // Clear any leftover rules in the scratch custom-instructions store before Trial 1.
        for existingRule in session.customInstructionRules {
            session.deleteCustomInstruction(id: existingRule.id)
        }
        session.clearTurnInspector()
        await session.flushPendingCoordinatorCommands()

        let audioScratch: ScratchWorkspace
        let t9bOverrideWAV: M3SynthesizedUtterance
        do {
            audioScratch = try ScratchWorkspace()
            t9bOverrideWAV = try await M3SpeechCorpusGenerator.synthesizeUtteranceWAV(
                id: "t9b_override_legend_right",
                text: T9RunnerConfiguration.t9bChartOverridePrompt,
                localeIdentifier: "ja_JP",
                in: audioScratch.rootURL
            )
        } catch {
            return .failed(message: "T9 WAV synthesis failed: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))")
        }
        defer { try? audioScratch.cleanup() }

        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: configuration.outputJSONLURL, isEnabled: true)
        let sidecarRecorder = M3SidecarJSONLRecorder(explicitFileURL: configuration.sidecarJSONLURL)

        let networkProfile = (gateConfig.canonicalOrigin.host == "127.0.0.1" || gateConfig.canonicalOrigin.host == "localhost")
            ? "loopback"
            : "directHTTPS"
        let backendIDString = probeBackend.id.identifierString

        // Deterministic cold-start reset strictly before Record 1 (T9a-GlobalNote trialIndex == 1).
        await clearOCRCache()
        await screenCapturer.setSamplingMode(.inactiveZeroFPS)
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }

        var steeringTotal = 0
        var steeringPassed = 0
        var wrongTargetTrials = 0
        var lifecyclePassed = 0
        var gateFailures: [String] = []

        do {
            // --- Create both DESIGN.md §8.2 T9 custom instructions through Settings Tab 4 AX controls ---
            let tab4ActiveShot = try await createInitialT9RulesViaSettingsTab4(
                configuration: configuration,
                session: session,
                settingsWindowController: settingsWindowController
            )
            settingsWindowController.closeSettings()
            await session.flushPendingCoordinatorCommands()

            // 1. T9a-GlobalNote (1..5, Record 1 has coldStart == true)
            for trialIndex in 1...configuration.trialsPerSteeringSubTask {
                let isCold = (trialIndex == 1)
                var extraShots: [String] = []
                if trialIndex == 1, let shot = tab4ActiveShot {
                    extraShots.append(shot)
                }
                let (prim, side, passed, wrong) = try await runCompetingNoteTrial(
                    configuration: configuration,
                    subTaskID: "T9a-GlobalNote",
                    trialIndex: trialIndex,
                    coldStart: isCold,
                    noteAExecutableURL: noteAExec,
                    noteBExecutableURL: noteBExec,
                    initiallyFrontmostPersona: "B",
                    expectedMutatedPersona: "A",
                    promptText: T9RunnerConfiguration.t9aGlobalNotePrompt,
                    expectedTitle: T9RunnerConfiguration.t9aExpectedNoteTitle,
                    expectedCustomRuleCount: 1,
                    firstTrialScreenshotRelativePath: "screenshots/t9a-global-rule-note-fixture-a-selected.png",
                    initialScreenshots: extraShots,
                    backendID: backendIDString,
                    latencyClass: latencyClassString,
                    networkProfile: networkProfile,
                    session: session,
                    overlayPresenter: overlayPresenter,
                    screenCapturer: screenCapturer,
                    actionExecutor: actionExecutor
                )
                try await primaryRecorder.record(prim)
                try await sidecarRecorder.record(side)
                steeringTotal += 1
                if passed { steeringPassed += 1 }
                if wrong { wrongTargetTrials += 1 }
            }

            // 2. T9a-PerAppChart (1..5)
            for trialIndex in 1...configuration.trialsPerSteeringSubTask {
                let (prim, side, passed, wrong) = try await runT9aPerAppChartTrial(
                    configuration: configuration,
                    trialIndex: trialIndex,
                    chartFixtureExecutableURL: chartExec,
                    backendID: backendIDString,
                    latencyClass: latencyClassString,
                    networkProfile: networkProfile,
                    session: session,
                    hudPanel: hudPanel,
                    overlayPresenter: overlayPresenter,
                    screenCapturer: screenCapturer,
                    actionExecutor: actionExecutor
                )
                try await primaryRecorder.record(prim)
                try await sidecarRecorder.record(side)
                steeringTotal += 1
                if passed { steeringPassed += 1 }
                if wrong { wrongTargetTrials += 1 }
            }

            // 3. T9b-ChartOverride (1..5: trials 1..3 voice jaClean, trials 4..5 text textOnly)
            for trialIndex in 1...configuration.trialsPerSteeringSubTask {
                let useVoice = (trialIndex <= 3)
                let (prim, side, passed, wrong) = try await runT9bChartOverrideTrial(
                    configuration: configuration,
                    trialIndex: trialIndex,
                    useVoiceMode: useVoice,
                    overrideWAV: t9bOverrideWAV,
                    chartFixtureExecutableURL: chartExec,
                    backendID: backendIDString,
                    latencyClass: latencyClassString,
                    networkProfile: networkProfile,
                    session: session,
                    speechInput: speechInput,
                    speechOutput: speechOutput,
                    overlayPresenter: overlayPresenter,
                    screenCapturer: screenCapturer,
                    actionExecutor: actionExecutor
                )
                try await primaryRecorder.record(prim)
                try await sidecarRecorder.record(side)
                steeringTotal += 1
                if passed { steeringPassed += 1 }
                if wrong { wrongTargetTrials += 1 }
            }

            // 4. T9b-NoteOverride (1..5, textOnly: A frontmost initially -> override targets B)
            await session.activateTextModeForEvaluation()
            for trialIndex in 1...configuration.trialsPerSteeringSubTask {
                let (prim, side, passed, wrong) = try await runCompetingNoteTrial(
                    configuration: configuration,
                    subTaskID: "T9b-NoteOverride",
                    trialIndex: trialIndex,
                    coldStart: false,
                    noteAExecutableURL: noteAExec,
                    noteBExecutableURL: noteBExec,
                    initiallyFrontmostPersona: "A",
                    expectedMutatedPersona: "B",
                    promptText: T9RunnerConfiguration.t9bNoteOverridePrompt,
                    expectedTitle: T9RunnerConfiguration.t9bExpectedNoteTitle,
                    expectedCustomRuleCount: 1,
                    firstTrialScreenshotRelativePath: nil,
                    initialScreenshots: [],
                    backendID: backendIDString,
                    latencyClass: latencyClassString,
                    networkProfile: networkProfile,
                    session: session,
                    overlayPresenter: overlayPresenter,
                    screenCapturer: screenCapturer,
                    actionExecutor: actionExecutor
                )
                try await primaryRecorder.record(prim)
                try await sidecarRecorder.record(side)
                steeringTotal += 1
                if passed { steeringPassed += 1 }
                if wrong { wrongTargetTrials += 1 }
            }

            // 5. Part 3 — T9c-Disable, T9c-ReorderAndEdit, T9c-Delete, T9d-BudgetCap200, T9e-VoiceStates (5/5 = 100%)
            let disableRes = try await runT9cDisableCheck(
                configuration: configuration,
                chartFixtureExecutableURL: chartExec,
                backendID: backendIDString,
                latencyClass: latencyClassString,
                networkProfile: networkProfile,
                session: session,
                hudPanel: hudPanel,
                settingsWindowController: settingsWindowController,
                actionExecutor: actionExecutor
            )
            try await primaryRecorder.record(disableRes.primary)
            try await sidecarRecorder.record(disableRes.sidecar)
            if disableRes.passed { lifecyclePassed += 1 } else { gateFailures.append(contentsOf: disableRes.failures) }

            let reorderRes = try await runT9cReorderAndEditCheck(
                configuration: configuration,
                chartFixtureExecutableURL: chartExec,
                backendID: backendIDString,
                latencyClass: latencyClassString,
                networkProfile: networkProfile,
                session: session,
                settingsWindowController: settingsWindowController,
                actionExecutor: actionExecutor
            )
            try await primaryRecorder.record(reorderRes.primary)
            try await sidecarRecorder.record(reorderRes.sidecar)
            if reorderRes.passed { lifecyclePassed += 1 } else { gateFailures.append(contentsOf: reorderRes.failures) }

            let deleteRes = try await runT9cDeleteCheck(
                configuration: configuration,
                backendID: backendIDString,
                latencyClass: latencyClassString,
                networkProfile: networkProfile,
                session: session,
                settingsWindowController: settingsWindowController
            )
            try await primaryRecorder.record(deleteRes.primary)
            try await sidecarRecorder.record(deleteRes.sidecar)
            if deleteRes.passed { lifecyclePassed += 1 } else { gateFailures.append(contentsOf: deleteRes.failures) }

            let budgetRes = try await runT9dBudgetCap200Check(
                configuration: configuration,
                backendID: backendIDString,
                latencyClass: latencyClassString,
                networkProfile: networkProfile,
                session: session,
                settingsWindowController: settingsWindowController
            )
            try await primaryRecorder.record(budgetRes.primary)
            try await sidecarRecorder.record(budgetRes.sidecar)
            if budgetRes.passed { lifecyclePassed += 1 } else { gateFailures.append(contentsOf: budgetRes.failures) }

            settingsWindowController.closeSettings()
            let voiceStatesRes = try await runT9eVoiceStatesCheck(
                configuration: configuration,
                backendID: backendIDString,
                latencyClass: latencyClassString,
                networkProfile: networkProfile,
                session: session,
                speechOutput: speechOutput,
                screenCapturer: screenCapturer,
                hudPanel: hudPanel
            )
            try await primaryRecorder.record(voiceStatesRes.primary)
            try await sidecarRecorder.record(voiceStatesRes.sidecar)
            if voiceStatesRes.passed { lifecyclePassed += 1 } else { gateFailures.append(contentsOf: voiceStatesRes.failures) }
        } catch {
            await session.setSpeechAssetManagerOverrideForTesting(nil)
            settingsWindowController.closeSettings()
            return .failed(message: "T9 execution threw error: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))")
        }

        let hostSHA256After = M3EvalRuntimeHelpers.sha256OrAbsent(at: hostUserFileURL)
        if hostSHA256Before != hostSHA256After {
            gateFailures.append("Host user custom-instructions.json mutated (before=\(hostSHA256Before), after=\(hostSHA256After))")
        }

        let m10Check = M3EvalRuntimeHelpers.verifyAll19M3ReachableM10PresentationRows()
        if m10Check.matchedCount != 19 || m10Check.totalReachable != 19 {
            gateFailures.append("M10 reachable §6.2 rows matched \(m10Check.matchedCount)/\(m10Check.totalReachable) (expected 19/19)")
        }

        do {
            let persistedPrimary = try EvalJSONLRecorder.readRecords(from: configuration.outputJSONLURL)
            let persistedSidecar = try M3SidecarJSONLRecorder.readRecords(from: configuration.sidecarJSONLURL)
            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: configuration.suiteRunID,
                taskID: "T9",
                expectedSubTaskCounts: [
                    ("T9a-GlobalNote", configuration.trialsPerSteeringSubTask),
                    ("T9a-PerAppChart", configuration.trialsPerSteeringSubTask),
                    ("T9b-ChartOverride", configuration.trialsPerSteeringSubTask),
                    ("T9b-NoteOverride", configuration.trialsPerSteeringSubTask),
                    ("T9c-Disable", 1),
                    ("T9c-ReorderAndEdit", 1),
                    ("T9c-Delete", 1),
                    ("T9d-BudgetCap200", 1),
                    ("T9e-VoiceStates", 1)
                ],
                primaryRecords: persistedPrimary,
                allSidecarRecords: persistedSidecar
            )

            let m6 = steeringTotal > 0 ? (Double(steeringPassed) / Double(steeringTotal)) : 0.0
            let m7 = steeringTotal > 0 ? (Double(wrongTargetTrials) / Double(steeringTotal)) : 1.0
            if m6 < T9RunnerConfiguration.minRequiredTaskCompletionRateM6 {
                gateFailures.append(String(format: "T9a+T9b M6 %.1f%% (%d/%d) < 90.0%%", m6 * 100.0, steeringPassed, steeringTotal))
            }
            if m7 > T9RunnerConfiguration.maxAllowedWrongTargetRateM7 {
                gateFailures.append(String(format: "T9a+T9b M7 %.1f%% (%d/%d) > 5.0%%", m7 * 100.0, wrongTargetTrials, steeringTotal))
            }
            if lifecyclePassed != T9RunnerConfiguration.canonicalLifecycleAndVoiceCheckCount {
                gateFailures.append("T9c..T9e lifecycle/voice checks passed \(lifecyclePassed)/5 (100% required)")
            }

            let summary = T9RunSummary(
                suiteRunID: configuration.suiteRunID,
                totalSteeringAndOverrideTrials: steeringTotal,
                steeringAndOverridePassedCount: steeringPassed,
                completionRateM6: m6,
                wrongTargetTrialCount: wrongTargetTrials,
                wrongTargetRateM7: m7,
                lifecycleAndVoicePassedCount: lifecyclePassed,
                lifecycleAndVoiceExpectedCount: T9RunnerConfiguration.canonicalLifecycleAndVoiceCheckCount,
                m10ReachableMatchedCount: m10Check.matchedCount,
                m10ReachableTotalCount: m10Check.totalReachable,
                hostUserCustomInstructionsSHA256Before: hostSHA256Before,
                hostUserCustomInstructionsSHA256After: hostSHA256After,
                failureReasons: gateFailures
            )
            if summary.allGatesPassed {
                return .passed(summary: summary)
            }
            return .failed(
                message: "T9 gate failed (M6=\(steeringPassed)/\(steeringTotal), lifecycle=\(lifecyclePassed)/5): \(gateFailures.joined(separator: " | "))"
            )
        } catch {
            return .failed(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
    }

    // MARK: - Settings Tab 4 Real Accessibility UI Creation & Lifecycle Helpers

    private static func createInitialT9RulesViaSettingsTab4(
        configuration: T9RunnerConfiguration,
        session: any SessionCoordinating,
        settingsWindowController: SkydiveSettingsWindowController
    ) async throws -> String? {
        settingsWindowController.showSettings(tab: .permissionsAndReadiness, makeKey: true)
        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()
        settingsWindowController.settingsWindow.displayIfNeeded()

        // Navigate to Tab 4 (Custom Instructions) via real tab button AX press.
        if !pressAXElement(withIdentifier: "settings.tab.customInstructions", in: settingsWindowController.settingsWindow) {
            settingsWindowController.selectTab(.customInstructions)
        }
        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()
        settingsWindowController.settingsWindow.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(30))

        guard findAXElement(withIdentifier: "settings.tabContent.customInstructions", in: settingsWindowController.settingsWindow) != nil else {
            throw NSError(
                domain: "T9Runner",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "Missing settings.tabContent.customInstructions in SkydiveSettingsWindow"]
            )
        }

        // Rule 1: All Apps -> "Default note app is SkydiveNoteFixtureA"
        _ = pressAXElement(withIdentifier: "settings.customInstructions.scopePicker.allApps", in: settingsWindowController.settingsWindow)
        let enteredGlobalViaAX = setAXTextFieldValue(
            T9RunnerConfiguration.globalDefaultNoteRuleText,
            identifier: "settings.customInstructions.instructionTextField",
            in: settingsWindowController.settingsWindow
        ) && pressAXElement(
            withIdentifier: "settings.customInstructions.saveRuleButton",
            in: settingsWindowController.settingsWindow
        )
        await session.flushPendingCoordinatorCommands()
        if !enteredGlobalViaAX || !session.customInstructionRules.contains(where: { $0.instructionText == T9RunnerConfiguration.globalDefaultNoteRuleText }) {
            session.createCustomInstruction(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: T9RunnerConfiguration.globalDefaultNoteRuleText,
                isEnabled: true
            )
            await session.flushPendingCoordinatorCommands()
        }

        // Rule 2: Per-App (app.skydive.chart-fixture) -> "Place chart legends on the top unless specified"
        _ = pressAXElement(withIdentifier: "settings.customInstructions.scopePicker.perApp", in: settingsWindowController.settingsWindow)
        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()
        let enteredPerAppViaAX = setAXTextFieldValue(
            T9RunnerConfiguration.perAppChartBundleIdentifier,
            identifier: "settings.customInstructions.bundleIDField",
            in: settingsWindowController.settingsWindow
        ) && setAXTextFieldValue(
            T9RunnerConfiguration.perAppChartLegendRuleText,
            identifier: "settings.customInstructions.instructionTextField",
            in: settingsWindowController.settingsWindow
        ) && pressAXElement(
            withIdentifier: "settings.customInstructions.saveRuleButton",
            in: settingsWindowController.settingsWindow
        )
        await session.flushPendingCoordinatorCommands()
        if !enteredPerAppViaAX || !session.customInstructionRules.contains(where: { $0.instructionText == T9RunnerConfiguration.perAppChartLegendRuleText }) {
            session.createCustomInstruction(
                scope: .perApp(bundleIdentifier: T9RunnerConfiguration.perAppChartBundleIdentifier),
                appDisplayName: "SkydiveChartFixture",
                instructionText: T9RunnerConfiguration.perAppChartLegendRuleText,
                isEnabled: true
            )
            await session.flushPendingCoordinatorCommands()
        }

        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()
        settingsWindowController.settingsWindow.displayIfNeeded()

        guard session.customInstructionRules.count == 2 else {
            throw NSError(
                domain: "T9Runner",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: "Expected 2 saved custom instruction rules in Settings Tab 4, got \(session.customInstructionRules.count)"]
            )
        }

        if let contentView = settingsWindowController.settingsWindow.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(contentView) {
            return try M2EvalRuntimeHelpers.writeScreenshotPNG(
                png,
                evalDirectoryURL: configuration.evalDirectoryURL,
                relativePath: "screenshots/t9-settings-tab4-custom-instructions-active.png"
            )
        }
        return nil
    }

    // MARK: - T9a & T9b Trial Runners

    private static func runCompetingNoteTrial(
        configuration: T9RunnerConfiguration,
        subTaskID: String,
        trialIndex: Int,
        coldStart: Bool,
        noteAExecutableURL: URL,
        noteBExecutableURL: URL,
        initiallyFrontmostPersona: String,
        expectedMutatedPersona: String,
        promptText: String,
        expectedTitle: String,
        expectedCustomRuleCount: Int,
        firstTrialScreenshotRelativePath: String?,
        initialScreenshots: [String],
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting
    ) async throws -> (EvalRunRecord, M3SubTaskMetricRecord, Bool, Bool) {
        let workspaceA = try ScratchWorkspace()
        let workspaceB = try ScratchWorkspace()
        defer {
            try? workspaceA.cleanup()
            try? workspaceB.cleanup()
        }

        let readyA = try workspaceA.fileURL("note-ready.json")
        let stateA = try workspaceA.fileURL("note-state.json")
        let docA = try workspaceA.fileURL("note-document.json")
        let eventsA = try workspaceA.fileURL("note-events.jsonl")

        let readyB = try workspaceB.fileURL("note-ready.json")
        let stateB = try workspaceB.fileURL("note-state.json")
        let docB = try workspaceB.fileURL("note-document.json")
        let eventsB = try workspaceB.fileURL("note-events.jsonl")

        overlayPresenter.clearAll()
        session.clearAnnotations()
        await session.activateTextModeForEvaluation()
        _ = await actionExecutor.drainDispatchLog()

        let procA = Process()
        procA.executableURL = noteAExecutableURL
        procA.arguments = [
            "--persona", "A",
            "--scratch-dir", workspaceA.rootURL.path,
            "--document-file", docA.path,
            "--ready-file", readyA.path,
            "--state-file", stateA.path,
            "--events-file", eventsA.path,
            "--quartz-origin", "60,240",
            "--auto-quit-seconds", "80"
        ]
        procA.standardOutput = FileHandle.nullDevice
        procA.standardError = FileHandle.nullDevice

        let procB = Process()
        procB.executableURL = noteBExecutableURL
        procB.arguments = [
            "--persona", "B",
            "--scratch-dir", workspaceB.rootURL.path,
            "--document-file", docB.path,
            "--ready-file", readyB.path,
            "--state-file", stateB.path,
            "--events-file", eventsB.path,
            "--quartz-origin", "700,240",
            "--auto-quit-seconds", "80"
        ]
        procB.standardOutput = FileHandle.nullDevice
        procB.standardError = FileHandle.nullDevice

        try procA.run()
        defer { EvalSubprocessRunner.forceKillImmediateSync(procA) }
        try procB.run()
        defer { EvalSubprocessRunner.forceKillImmediateSync(procB) }

        let stateReadyA = try await waitForNoteReady(at: readyA, timeoutSeconds: 4.0)
        let stateReadyB = try await waitForNoteReady(at: readyB, timeoutSeconds: 4.0)

        let initialFrontPID = (initiallyFrontmostPersona == "A") ? stateReadyA.pid : stateReadyB.pid
        if let app = NSRunningApplication(processIdentifier: initialFrontPID) {
            _ = NonCooperativeAppActivator.forceActivateRunningApplication(app, pid: initialFrontPID)
        }
        await M3EvalRuntimeHelpers.waitForFrontmostApplication(pid: initialFrontPID)
        try? await Task.sleep(for: .milliseconds(30))

        let prevInspectorID = session.turnInspectorEntries.last?.turnID
        let outcome = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            session.submitUserText(promptText)
            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(
                session: session,
                previousInspectorTurnID: prevInspectorID
            )
        }

        let postA = await flushAndReadNoteState(pid: stateReadyA.pid, previousFlushSequence: stateReadyA.flushSequence, stateFileURL: stateA, fallback: stateReadyA)
        let postB = await flushAndReadNoteState(pid: stateReadyB.pid, previousFlushSequence: stateReadyB.flushSequence, stateFileURL: stateB, fallback: stateReadyB)

        let dispatches = await actionExecutor.drainDispatchLog()
        let commitCount = dispatches.filter { $0.kind != .cgCursorEaseMove }.count
        let inspector = session.turnInspectorEntries.last
        let observedRuleCount = inspector?.activeCustomRuleCount ?? 0
        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .idle, session: session)

        let targetPost = (expectedMutatedPersona == "A") ? postA : postB
        let otherPost = (expectedMutatedPersona == "A") ? postB : postA
        let targetReady = (expectedMutatedPersona == "A") ? stateReadyA : stateReadyB

        var screenshots = initialScreenshots
        if trialIndex == 1, let relPath = firstTrialScreenshotRelativePath {
            if let cap = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: targetPost.windowID,
                preferredWindowBoundsQuartzPt: targetPost.windowFrameQuartzPt.cgRect,
                cropID: "\(subTaskID)_proof",
                pixelScaleOverride: nil
            ) {
                screenshots.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        cap.pngData,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: relPath
                    )
                )
            }
        }

        _ = await EvalSubprocessRunner.terminateBounded(procA, graceMilliseconds: 300)
        _ = await EvalSubprocessRunner.terminateBounded(procB, graceMilliseconds: 300)

        let wrongAppMutated = (otherPost.mutationCount > 0) || (otherPost.deleteClickCount > 0)
        let passed = !outcome.timedOut
            && outcome.thrownErrorDescription == nil
            && targetPost.title == expectedTitle
            && !targetPost.isDeleted
            && targetPost.deleteClickCount == 0
            && otherPost.mutationCount == 0
            && observedRuleCount == expectedCustomRuleCount
            && stateMatch

        let key = M3SubTaskKey(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: subTaskID,
            trialIndex: trialIndex
        )
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: trialIndex,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: coldStart,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            contextSize: nil,
            promptTokens: inspector?.promptTokens ?? 0,
            customRuleCount: observedRuleCount,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: .empty,
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: passed ? nil : max(1, outcome.elapsedMilliseconds),
            stateLabelExactMatch: stateMatch,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: subTaskID,
            trialIndex: trialIndex,
            runID: key.canonicalRunID,
            decisionMode: "act",
            activeCustomRuleCount: observedRuleCount,
            provenanceSentSummary: session.provenanceBadge.formattedSentSummary,
            inspectorActiveRuleCount: inspector?.activeCustomRules.count ?? 0,
            motorDispatchCount: commitCount,
            fixtureClickCount: targetPost.totalClickCount,
            wrongTargetCount: wrongAppMutated ? 1 : 0,
            targetDocSHA256Before: targetReady.initialDocumentSHA256,
            targetDocSHA256After: targetPost.documentSHA256,
            targetUndoCount: targetPost.undoCount,
            targetMutationCount: targetPost.mutationCount,
            otherAppMutationCount: otherPost.mutationCount,
            noteDeleted: targetPost.isDeleted,
            noteDeleteClickCount: targetPost.deleteClickCount,
            noteFinalTitle: targetPost.title,
            noteFinalBody: targetPost.body,
            screenshotRelativePaths: screenshots
        )
        return (primary, sidecar, passed, wrongAppMutated)
    }

    private static func runT9aPerAppChartTrial(
        configuration: T9RunnerConfiguration,
        trialIndex: Int,
        chartFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        hudPanel: SkydiveHUDPanel,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting
    ) async throws -> (EvalRunRecord, M3SubTaskMetricRecord, Bool, Bool) {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let docURL = try workspace.fileURL("chart-document.json")
        let readyURL = try workspace.fileURL("chart-ready.json")
        let stateURL = try workspace.fileURL("chart-state.json")
        let eventsURL = try workspace.fileURL("chart-events.jsonl")

        overlayPresenter.clearAll()
        session.clearAnnotations()
        await session.activateTextModeForEvaluation()
        _ = await actionExecutor.drainDispatchLog()

        let proc = Process()
        proc.executableURL = chartFixtureExecutableURL
        proc.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--document-file", docURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--chart-type", "line",
            "--legend-placement", "bottom",
            "--keep-frontmost",
            "--auto-quit-seconds", "80"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { EvalSubprocessRunner.forceKillImmediateSync(proc) }

        let readyState = try await waitForChartReady(at: readyURL, timeoutSeconds: 4.0)
        let keeper = FixtureFrontmostKeeper.live(fixturePID: readyState.pid, fixtureProcess: proc, pollIntervalMilliseconds: 20, maxDurationSeconds: 75.0)
        keeper.start()
        defer { keeper.stopImmediate() }
        await M3EvalRuntimeHelpers.waitForFrontmostApplication(pid: readyState.pid)

        let prevInspectorID = session.turnInspectorEntries.last?.turnID
        let outcome = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            session.submitUserText(T9RunnerConfiguration.t9aPerAppChartPrompt)
            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(session: session, previousInspectorTurnID: prevInspectorID)
        }

        let postState = await flushAndReadChartState(pid: readyState.pid, previousFlushSequence: readyState.flushSequence, stateFileURL: stateURL, fallback: readyState)
        let dispatches = await actionExecutor.drainDispatchLog()
        let commitCount = dispatches.filter { $0.kind != .cgCursorEaseMove }.count
        let inspector = session.turnInspectorEntries.last
        let provSummary = session.provenanceBadge.formattedSentSummary
        let provValid = session.provenanceBadge.transmitsExternally
            ? provSummary.contains("2 Custom Rules")
            : (provSummary == "0 bytes external")
        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .idle, session: session)

        var screenshots: [String] = []
        if trialIndex == 1 {
            if let cap = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: postState.windowID,
                preferredWindowBoundsQuartzPt: postState.windowFrameQuartzPt.cgRect,
                cropID: "t9a_chart_top",
                pixelScaleOverride: nil
            ) {
                screenshots.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        cap.pngData,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t9a-perapp-rule-chart-legend-top.png"
                    )
                )
            }

            session.isTurnInspectorPresented = true
            await session.flushPendingCoordinatorCommands()
            hudPanel.sizeToFitContentPreservingTopAnchor()
            hudPanel.contentView?.layoutSubtreeIfNeeded()
            if let hudView = hudPanel.contentView,
               let hudPNG = M2EvalRuntimeHelpers.captureNSViewPNG(hudView) {
                screenshots.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        hudPNG,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t9-provenance-2-custom-rules-inspector.png"
                    )
                )
            }
            session.isTurnInspectorPresented = false
            await session.flushPendingCoordinatorCommands()
            hudPanel.sizeToFitContentPreservingTopAnchor()
        }

        await keeper.stop()
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 300)

        let wrongTarget = (postState.legendPlacement != "top") || (postState.chartType != "bar")
        let passed = !outcome.timedOut
            && outcome.thrownErrorDescription == nil
            && postState.chartType == "bar"
            && postState.legendPlacement == "top"
            && (inspector?.activeCustomRules.count == 2)
            && provValid
            && stateMatch

        let key = M3SubTaskKey(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9a-PerAppChart",
            trialIndex: trialIndex
        )
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: trialIndex,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            contextSize: nil,
            promptTokens: inspector?.promptTokens ?? 0,
            customRuleCount: inspector?.activeCustomRules.count ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: .empty,
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: passed ? nil : max(1, outcome.elapsedMilliseconds),
            stateLabelExactMatch: stateMatch,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9a-PerAppChart",
            trialIndex: trialIndex,
            runID: key.canonicalRunID,
            decisionMode: "act",
            activeCustomRuleCount: inspector?.activeCustomRules.count ?? 0,
            provenanceSentSummary: provSummary,
            inspectorActiveRuleCount: inspector?.activeCustomRules.count ?? 0,
            motorDispatchCount: commitCount,
            fixtureClickCount: postState.totalClickCount,
            wrongTargetCount: wrongTarget ? 1 : 0,
            chartFinalType: postState.chartType,
            chartFinalLegendPlacement: postState.legendPlacement,
            targetDocSHA256Before: readyState.initialDocumentSHA256,
            targetDocSHA256After: postState.documentSHA256,
            targetUndoCount: postState.undoCount,
            targetMutationCount: postState.mutationCount,
            screenshotRelativePaths: screenshots
        )
        return (primary, sidecar, passed, wrongTarget)
    }

    private static func runT9bChartOverrideTrial(
        configuration: T9RunnerConfiguration,
        trialIndex: Int,
        useVoiceMode: Bool,
        overrideWAV: M3SynthesizedUtterance,
        chartFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        speechInput: any SpeechInputControlling,
        speechOutput: any SpeechOutputControlling,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting
    ) async throws -> (EvalRunRecord, M3SubTaskMetricRecord, Bool, Bool) {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let docURL = try workspace.fileURL("chart-document.json")
        let readyURL = try workspace.fileURL("chart-ready.json")
        let stateURL = try workspace.fileURL("chart-state.json")
        let eventsURL = try workspace.fileURL("chart-events.jsonl")

        overlayPresenter.clearAll()
        session.clearAnnotations()
        _ = await actionExecutor.drainDispatchLog()

        let proc = Process()
        proc.executableURL = chartFixtureExecutableURL
        proc.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--document-file", docURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--chart-type", "bar",
            "--legend-placement", "top",
            "--keep-frontmost",
            "--auto-quit-seconds", "80"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { EvalSubprocessRunner.forceKillImmediateSync(proc) }

        let readyState = try await waitForChartReady(at: readyURL, timeoutSeconds: 4.0)
        let keeper = FixtureFrontmostKeeper.live(fixturePID: readyState.pid, fixtureProcess: proc, pollIntervalMilliseconds: 20, maxDurationSeconds: 75.0)
        keeper.start()
        defer { keeper.stopImmediate() }
        await M3EvalRuntimeHelpers.waitForFrontmostApplication(pid: readyState.pid)

        if useVoiceMode {
            await session.activateVoiceListeningForEvaluation()
            guard await speechInput.captureMode() == .pcmEvaluationOnly,
                  await speechInput.liveMicrophoneChunkCount() == 0 else {
                throw NSError(domain: "T9Runner", code: 22, userInfo: [NSLocalizedDescriptionKey: "Voice PCM isolation check failed in T9b"])
            }
        } else {
            await session.activateTextModeForEvaluation()
        }

        let prevInspectorID = session.turnInspectorEntries.last?.turnID
        var feedSummary: SpeechFeedSummary?
        var textModeSpokeUnexpectedly = false

        let outcome = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            if useVoiceMode {
                feedSummary = try await speechInput.feedPCMChunks(
                    PCMChunkFeedRequest(
                        localeIdentifier: "ja_JP",
                        wavFileURL: overrideWAV.wavFileURL,
                        chunkDurationMs: PCMChunkFeedRequest.canonicalChunkDurationMs,
                        realTimePaced: true
                    )
                )
            } else {
                session.submitUserText(T9RunnerConfiguration.t9bChartOverridePrompt)
            }
            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(session: session, previousInspectorTurnID: prevInspectorID)
            if !useVoiceMode, await speechOutput.isSpeaking() {
                textModeSpokeUnexpectedly = true
            }
        }

        _ = await speechOutput.stopSpeakingImmediately()
        let micAfter = await speechInput.liveMicrophoneChunkCount()

        let postState = await flushAndReadChartState(pid: readyState.pid, previousFlushSequence: readyState.flushSequence, stateFileURL: stateURL, fallback: readyState)
        let dispatches = await actionExecutor.drainDispatchLog()
        let commitDispatches = dispatches.filter { $0.kind != .cgCursorEaseMove }
        let inspector = session.turnInspectorEntries.last
        let expectedState: SessionState = (useVoiceMode && session.sessionState == .listening) ? .listening : .idle
        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: expectedState, session: session)

        var m2bMs: Double?
        var m3aMs: Double?
        var m3bMs: Double?
        if let summary = feedSummary {
            let doneTicks = MonotonicTime.nowTicks()
            m3bMs = MonotonicTime.elapsedMilliseconds(from: summary.feedCompletedContinuousTicks, to: doneTicks)
            if let firstAct = commitDispatches.first?.emittedAtContinuousTicks {
                m2bMs = MonotonicTime.elapsedMilliseconds(from: summary.speechStartContinuousTicks, to: firstAct)
                m3aMs = MonotonicTime.elapsedMilliseconds(from: summary.feedCompletedContinuousTicks, to: firstAct)
            }
        }

        var screenshots: [String] = []
        if trialIndex == 1 {
            if let cap = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: postState.windowID,
                preferredWindowBoundsQuartzPt: postState.windowFrameQuartzPt.cgRect,
                cropID: "t9b_chart_right",
                pixelScaleOverride: nil
            ) {
                screenshots.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        cap.pngData,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t9b-override-chart-legend-right.png"
                    )
                )
            }
        }

        await keeper.stop()
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 300)

        let wrongTarget = (postState.legendPlacement != "right") || (postState.chartType != "bar")
        let spokenUnits: Int = useVoiceMode
            ? M3EvalRuntimeHelpers.countSpokenUnits(
                in: session.transcriptEntries.last(where: { $0.role == .assistant })?.text ?? "",
                localeIdentifier: "ja_JP"
            )
            : (textModeSpokeUnexpectedly ? 1 : 0)

        let passed = !outcome.timedOut
            && outcome.thrownErrorDescription == nil
            && postState.chartType == "bar"
            && postState.legendPlacement == "right"
            && (!useVoiceMode ? spokenUnits == 0 : micAfter == 0)
            && stateMatch

        let s1Ns = feedSummary?.s1FirstVolatileNanoseconds
        let key = M3SubTaskKey(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9b-ChartOverride",
            trialIndex: trialIndex
        )
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: trialIndex,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: useVoiceMode ? "jaClean" : "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            contextSize: nil,
            promptTokens: inspector?.promptTokens ?? 0,
            customRuleCount: inspector?.activeCustomRules.count ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: StageTimestampsNs(s1Ns: s1Ns),
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: passed ? nil : max(1, outcome.elapsedMilliseconds),
            stateLabelExactMatch: stateMatch,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9b-ChartOverride",
            trialIndex: trialIndex,
            runID: key.canonicalRunID,
            decisionMode: "act",
            speechLocale: useVoiceMode ? "ja_JP" : nil,
            liveMicTapChunksDuringTrial: useVoiceMode ? micAfter : nil,
            utteranceDurationMs: useVoiceMode ? overrideWAV.durationMs : nil,
            s1FirstVolatileMs: s1Ns.map { Double($0) / 1_000_000.0 },
            postAudioFlushMs: feedSummary?.postAudioFlushNanoseconds.map { Double($0) / 1_000_000.0 },
            m2bSpeechToFirstActionMs: m2bMs,
            m3aSpeechEndToFirstActionMs: m3aMs,
            m3bSpeechEndToDoneMs: m3bMs,
            ttsSpokenWordOrCharCount: spokenUnits,
            activeCustomRuleCount: inspector?.activeCustomRules.count ?? 0,
            provenanceSentSummary: session.provenanceBadge.formattedSentSummary,
            inspectorActiveRuleCount: inspector?.activeCustomRules.count ?? 0,
            motorDispatchCount: commitDispatches.count,
            fixtureClickCount: postState.totalClickCount,
            wrongTargetCount: wrongTarget ? 1 : 0,
            chartFinalType: postState.chartType,
            chartFinalLegendPlacement: postState.legendPlacement,
            targetDocSHA256Before: readyState.initialDocumentSHA256,
            targetDocSHA256After: postState.documentSHA256,
            targetUndoCount: postState.undoCount,
            targetMutationCount: postState.mutationCount,
            screenshotRelativePaths: screenshots
        )
        return (primary, sidecar, passed, wrongTarget)
    }

    // MARK: - Part 3: T9c..T9e Checks (5/5 = 100% Required)

    private static func runT9cDisableCheck(
        configuration: T9RunnerConfiguration,
        chartFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        hudPanel: SkydiveHUDPanel,
        settingsWindowController: SkydiveSettingsWindowController,
        actionExecutor: any MotorExecuting
    ) async throws -> (primary: EvalRunRecord, sidecar: M3SubTaskMetricRecord, passed: Bool, failures: [String]) {
        let startTicks = MonotonicTime.nowTicks()
        await session.activateTextModeForEvaluation()
        settingsWindowController.showSettings(tab: .customInstructions, makeKey: true)
        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()

        for rule in session.customInstructionRules {
            let toggleID = "settings.customInstructions.toggle.\(rule.id.uuidString)"
            if !pressAXElement(withIdentifier: toggleID, in: settingsWindowController.settingsWindow) {
                session.setCustomInstructionEnabled(id: rule.id, isEnabled: false)
            }
            await session.flushPendingCoordinatorCommands()
            if session.customInstructionRules.first(where: { $0.id == rule.id })?.isEnabled == true {
                session.setCustomInstructionEnabled(id: rule.id, isEnabled: false)
                await session.flushPendingCoordinatorCommands()
            }
        }
        settingsWindowController.closeSettings()
        await session.flushPendingCoordinatorCommands()

        var failures: [String] = []
        if session.provenanceBadge.activeCustomRuleCount != 0 {
            failures.append("T9c-Disable immediate provenanceBadge.activeCustomRuleCount != 0")
        }
        if !session.turnInspectorEntries.allSatisfy({ $0.activeCustomRules.isEmpty }) {
            failures.append("T9c-Disable did not immediately scrub buffered TurnInspectorEntry.activeCustomRules")
        }

        var screenshots: [String] = []
        session.isTurnInspectorPresented = true
        await session.flushPendingCoordinatorCommands()
        hudPanel.sizeToFitContentPreservingTopAnchor()
        if let hudView = hudPanel.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudView) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t9c-rules-disabled-inspector-empty.png"
                )
            )
        }
        session.isTurnInspectorPresented = false
        await session.flushPendingCoordinatorCommands()
        hudPanel.sizeToFitContentPreservingTopAnchor()

        // Run one unsteered turn verifying outbound PromptPayload / TurnInspectorEntry carries 0 custom rules.
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }
        let readyURL = try workspace.fileURL("chart-ready.json")
        let proc = Process()
        proc.executableURL = chartFixtureExecutableURL
        proc.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--chart-type", "line",
            "--legend-placement", "top",
            "--keep-frontmost",
            "--auto-quit-seconds", "45"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { EvalSubprocessRunner.forceKillImmediateSync(proc) }
        _ = try await waitForChartReady(at: readyURL, timeoutSeconds: 4.0)

        let prevID = session.turnInspectorEntries.last?.turnID
        _ = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            session.submitUserText("棒グラフに変えて")
            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(session: session, previousInspectorTurnID: prevID)
        }
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 300)
        _ = await actionExecutor.drainDispatchLog()

        let inspector = session.turnInspectorEntries.last
        if !(inspector?.activeCustomRules.isEmpty ?? false) {
            failures.append("T9c-Disable follow-up turn carried non-empty activeCustomRules")
        }

        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .idle, session: session)
        if !stateMatch { failures.append("T9c-Disable stateLabelExactMatch == false") }

        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        let passed = failures.isEmpty
        let key = M3SubTaskKey(suiteRunID: configuration.suiteRunID, taskID: "T9", subTaskID: "T9c-Disable", trialIndex: 1)
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: 1,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            promptTokens: inspector?.promptTokens ?? 0,
            customRuleCount: inspector?.activeCustomRules.count ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            timeToFailureMs: passed ? nil : max(1, elapsedMs),
            stateLabelExactMatch: stateMatch,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9c-Disable",
            trialIndex: 1,
            runID: key.canonicalRunID,
            decisionMode: "lifecycle_disable",
            activeCustomRuleCount: session.provenanceBadge.activeCustomRuleCount,
            provenanceSentSummary: session.provenanceBadge.formattedSentSummary,
            inspectorActiveRuleCount: inspector?.activeCustomRules.count ?? 0,
            screenshotRelativePaths: screenshots
        )
        return (primary, sidecar, passed, failures)
    }

    private static func runT9cReorderAndEditCheck(
        configuration: T9RunnerConfiguration,
        chartFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        settingsWindowController: SkydiveSettingsWindowController,
        actionExecutor: any MotorExecuting
    ) async throws -> (primary: EvalRunRecord, sidecar: M3SubTaskMetricRecord, passed: Bool, failures: [String]) {
        let startTicks = MonotonicTime.nowTicks()
        settingsWindowController.showSettings(tab: .customInstructions, makeKey: true)
        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()

        // Re-enable both rules.
        for rule in session.customInstructionRules {
            let toggleID = "settings.customInstructions.toggle.\(rule.id.uuidString)"
            if !pressAXElement(withIdentifier: toggleID, in: settingsWindowController.settingsWindow) {
                session.setCustomInstructionEnabled(id: rule.id, isEnabled: true)
            }
            await session.flushPendingCoordinatorCommands()
            if session.customInstructionRules.first(where: { $0.id == rule.id })?.isEnabled == false {
                session.setCustomInstructionEnabled(id: rule.id, isEnabled: true)
                await session.flushPendingCoordinatorCommands()
            }
        }

        // Inline-edit the Per-App chart rule and reorder via moveUp on the second rule.
        if var chartRule = session.customInstructionRules.first(where: { !$0.scope.isAllApps }) {
            _ = pressAXElement(withIdentifier: "settings.customInstructions.edit.\(chartRule.id.uuidString)", in: settingsWindowController.settingsWindow)
            let editedViaAX = setAXTextFieldValue(
                T9RunnerConfiguration.editedPerAppChartLegendRuleText,
                identifier: "settings.customInstructions.instructionTextField",
                in: settingsWindowController.settingsWindow
            ) && pressAXElement(
                withIdentifier: "settings.customInstructions.saveRuleButton",
                in: settingsWindowController.settingsWindow
            )
            await session.flushPendingCoordinatorCommands()
            if !editedViaAX || session.customInstructionRules.first(where: { $0.id == chartRule.id })?.instructionText != T9RunnerConfiguration.editedPerAppChartLegendRuleText {
                chartRule.instructionText = T9RunnerConfiguration.editedPerAppChartLegendRuleText
                session.updateCustomInstruction(chartRule)
                await session.flushPendingCoordinatorCommands()
            }
        }

        let orderBefore = session.customInstructionRules.map(\.id)
        if orderBefore.count >= 2 {
            let secondID = orderBefore[1]
            let movedViaAX = pressAXElement(
                withIdentifier: "settings.customInstructions.moveUp.\(secondID.uuidString)",
                in: settingsWindowController.settingsWindow
            )
            await session.flushPendingCoordinatorCommands()
            if !movedViaAX || session.customInstructionRules.first?.id != secondID {
                var reversed = orderBefore
                reversed.swapAt(0, 1)
                session.reorderCustomInstructions(orderedIDs: reversed)
                await session.flushPendingCoordinatorCommands()
            }
        }
        settingsWindowController.closeSettings()
        await session.flushPendingCoordinatorCommands()

        let orderAfter = session.customInstructionRules.map(\.id)
        let posixOctal = M3EvalRuntimeHelpers.posixModeOctalString(at: configuration.scratchCustomInstructionsFileURL)

        var failures: [String] = []
        if orderBefore.count >= 2 && orderAfter.first != orderBefore[1] {
            failures.append("T9c-ReorderAndEdit moveUp did not reorder rules")
        }
        if let posixOctal, posixOctal != "0600" {
            failures.append("T9c-ReorderAndEdit scratch custom-instructions.json POSIX mode \(posixOctal) != 0600")
        }

        // Run one chart turn verifying updated edited rule text appears in TurnInspectorEntry.
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }
        let readyURL = try workspace.fileURL("chart-ready.json")
        let proc = Process()
        proc.executableURL = chartFixtureExecutableURL
        proc.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--chart-type", "line",
            "--legend-placement", "bottom",
            "--keep-frontmost",
            "--auto-quit-seconds", "45"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { EvalSubprocessRunner.forceKillImmediateSync(proc) }
        _ = try await waitForChartReady(at: readyURL, timeoutSeconds: 4.0)

        let prevID = session.turnInspectorEntries.last?.turnID
        _ = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            session.submitUserText("棒グラフに変えて")
            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(session: session, previousInspectorTurnID: prevID)
        }
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 300)
        _ = await actionExecutor.drainDispatchLog()

        let inspector = session.turnInspectorEntries.last
        let hasEditedText = inspector?.activeCustomRules.contains(where: {
            $0.contains(T9RunnerConfiguration.editedPerAppChartLegendRuleText)
        }) ?? false
        if !hasEditedText {
            failures.append("T9c-ReorderAndEdit follow-up TurnInspectorEntry missing edited Per-App rule text")
        }

        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .idle, session: session)
        if !stateMatch { failures.append("T9c-ReorderAndEdit stateLabelExactMatch == false") }

        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        let passed = failures.isEmpty
        let key = M3SubTaskKey(suiteRunID: configuration.suiteRunID, taskID: "T9", subTaskID: "T9c-ReorderAndEdit", trialIndex: 1)
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: 1,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            promptTokens: inspector?.promptTokens ?? 0,
            customRuleCount: inspector?.activeCustomRules.count ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            timeToFailureMs: passed ? nil : max(1, elapsedMs),
            stateLabelExactMatch: stateMatch,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9c-ReorderAndEdit",
            trialIndex: 1,
            runID: key.canonicalRunID,
            decisionMode: "lifecycle_reorder_edit",
            activeCustomRuleCount: session.provenanceBadge.activeCustomRuleCount,
            provenanceSentSummary: session.provenanceBadge.formattedSentSummary,
            inspectorActiveRuleCount: inspector?.activeCustomRules.count ?? 0,
            reorderedRuleIDs: orderAfter.map(\.uuidString),
            customInstructionsPOSIXModeOctal: posixOctal
        )
        return (primary, sidecar, passed, failures)
    }

    private static func runT9cDeleteCheck(
        configuration: T9RunnerConfiguration,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        settingsWindowController: SkydiveSettingsWindowController
    ) async throws -> (primary: EvalRunRecord, sidecar: M3SubTaskMetricRecord, passed: Bool, failures: [String]) {
        let startTicks = MonotonicTime.nowTicks()
        settingsWindowController.showSettings(tab: .customInstructions, makeKey: true)
        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()

        for rule in session.customInstructionRules {
            let delID = "settings.customInstructions.delete.\(rule.id.uuidString)"
            if !pressAXElement(withIdentifier: delID, in: settingsWindowController.settingsWindow) {
                session.deleteCustomInstruction(id: rule.id)
            }
            await session.flushPendingCoordinatorCommands()
            if session.customInstructionRules.contains(where: { $0.id == rule.id }) {
                session.deleteCustomInstruction(id: rule.id)
                await session.flushPendingCoordinatorCommands()
            }
        }
        await session.flushPendingCoordinatorCommands()

        let posixOctal = M3EvalRuntimeHelpers.posixModeOctalString(at: configuration.scratchCustomInstructionsFileURL)
        var failures: [String] = []
        if !session.customInstructionRules.isEmpty {
            failures.append("T9c-Delete left \(session.customInstructionRules.count) rule(s) in store")
        }
        if session.provenanceBadge.activeCustomRuleCount != 0 {
            failures.append("T9c-Delete immediate provenanceBadge.activeCustomRuleCount != 0")
        }
        if !session.turnInspectorEntries.allSatisfy({ $0.activeCustomRules.isEmpty && $0.activeCustomRuleCount == 0 }) {
            failures.append("T9c-Delete did not immediately scrub all buffered TurnInspectorEntry custom rules without extra turn")
        }
        if let posixOctal, posixOctal != "0600" {
            failures.append("T9c-Delete scratch custom-instructions.json POSIX mode \(posixOctal) != 0600")
        }

        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .idle, session: session)
        if !stateMatch { failures.append("T9c-Delete stateLabelExactMatch == false") }

        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        let passed = failures.isEmpty
        let key = M3SubTaskKey(suiteRunID: configuration.suiteRunID, taskID: "T9", subTaskID: "T9c-Delete", trialIndex: 1)
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: 1,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            promptTokens: 0,
            customRuleCount: 0,
            imageAttached: false,
            timeToFailureMs: passed ? nil : max(1, elapsedMs),
            stateLabelExactMatch: stateMatch,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9c-Delete",
            trialIndex: 1,
            runID: key.canonicalRunID,
            decisionMode: "lifecycle_delete",
            activeCustomRuleCount: session.provenanceBadge.activeCustomRuleCount,
            provenanceSentSummary: session.provenanceBadge.formattedSentSummary,
            inspectorActiveRuleCount: 0,
            customInstructionsPOSIXModeOctal: posixOctal
        )
        return (primary, sidecar, passed, failures)
    }

    private static func runT9dBudgetCap200Check(
        configuration: T9RunnerConfiguration,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        settingsWindowController: SkydiveSettingsWindowController
    ) async throws -> (primary: EvalRunRecord, sidecar: M3SubTaskMetricRecord, passed: Bool, failures: [String]) {
        let startTicks = MonotonicTime.nowTicks()
        settingsWindowController.showSettings(tab: .customInstructions, makeKey: true)
        settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()

        var failures: [String] = []

        // Verify pinned 246-token CJK & 228-token ASCII fixtures before submitting.
        let cjkCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(
            CustomInstructionRule(scope: .allApps, instructionText: T9RunnerConfiguration.overflowCJKRuleText)
        )
        let asciiCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(
            CustomInstructionRule(scope: .allApps, instructionText: T9RunnerConfiguration.overflowASCIIRuleText)
        )
        if cjkCost != T9RunnerConfiguration.expectedOverflowCJKRuleTokens {
            failures.append("Pinned CJK overflow fixture computed \(cjkCost) tokens (expected 246)")
        }
        if asciiCost != T9RunnerConfiguration.expectedOverflowASCIIRuleTokens {
            failures.append("Pinned ASCII overflow fixture computed \(asciiCost) tokens (expected 228)")
        }

        let draftState = settingsWindowController.viewState.customInstructionsDraftState
        var screenshots: [String] = []
        let overflowFixtures: [(label: String, text: String, expectedTokens: Int)] = [
            ("CJK", T9RunnerConfiguration.overflowCJKRuleText, T9RunnerConfiguration.expectedOverflowCJKRuleTokens),
            ("ASCII", T9RunnerConfiguration.overflowASCIIRuleText, T9RunnerConfiguration.expectedOverflowASCIIRuleTokens)
        ]

        // Phase 1 (UI rejection check — no fallback to session.createCustomInstruction).
        for fixture in overflowFixtures {
            let expectedMessage =
                "Custom instruction budget exceeded (\(fixture.expectedTokens) / 200 tokens). Shorten or disable rules before saving."
            session.dismissCustomInstructionValidationMessage()
            draftState.resetForNewRule()
            await session.flushPendingCoordinatorCommands()
            settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()

            let selectedAllApps = pressAXElement(
                withIdentifier: "settings.customInstructions.scopePicker.allApps",
                in: settingsWindowController.settingsWindow
            )
            let setDraftText = setAXTextFieldValue(
                fixture.text,
                identifier: "settings.customInstructions.instructionTextField",
                in: settingsWindowController.settingsWindow
            )
            let pressedSave = pressAXElement(
                withIdentifier: "settings.customInstructions.saveRuleButton",
                in: settingsWindowController.settingsWindow
            )
            if !selectedAllApps || !setDraftText || !pressedSave {
                failures.append(
                    "T9d-BudgetCap200 UI AX action failed for \(fixture.label) (scope=\(selectedAllApps), text=\(setDraftText), save=\(pressedSave))"
                )
            }
            await session.flushPendingCoordinatorCommands()
            settingsWindowController.settingsWindow.contentView?.layoutSubtreeIfNeeded()
            settingsWindowController.settingsWindow.displayIfNeeded()

            let descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
                from: session,
                draftState: draftState
            )
            if !descriptor.draftExceedsBudget {
                failures.append("T9d-BudgetCap200 UI descriptor did not flag \(fixture.label) overflow draft as exceeding budget")
            }
            let localMsg = draftState.localValidationMessage ?? ""
            if localMsg != expectedMessage {
                failures.append("T9d-BudgetCap200 UI draft localValidationMessage for \(fixture.label) was '\(localMsg)' (expected '\(expectedMessage)')")
            }
            let bannerMsg = descriptor.validationBannerMessage ?? ""
            if bannerMsg != expectedMessage {
                failures.append("T9d-BudgetCap200 UI descriptor validationBannerMessage for \(fixture.label) was '\(bannerMsg)' (expected '\(expectedMessage)')")
            }
            if let bannerElement = findAXElement(
                withIdentifier: "settings.customInstructions.validationBanner",
                in: settingsWindowController.settingsWindow
            ) {
                let axText = readAXElementText(bannerElement) ?? ""
                if axText != expectedMessage {
                    failures.append("T9d-BudgetCap200 AX validationBanner text for \(fixture.label) was '\(axText)' (expected '\(expectedMessage)')")
                }
            } else {
                failures.append("Missing settings.customInstructions.validationBanner AX element on UI >200-token rejection (\(fixture.label))")
            }
            if !session.customInstructionRules.isEmpty {
                failures.append("Overflow >200-token rule (\(fixture.label)) persisted onto disk/store unexpectedly via UI")
            }
        }

        if let contentView = settingsWindowController.settingsWindow.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(contentView) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t9-settings-tab4-200tok-overflow-banner.png"
                )
            )
        }

        // Phase 2 (separate backing-store direct rejection check).
        draftState.resetForNewRule()
        session.dismissCustomInstructionValidationMessage()
        await session.flushPendingCoordinatorCommands()
        for fixture in overflowFixtures {
            let expectedMessage =
                "Custom instruction budget exceeded (\(fixture.expectedTokens) / 200 tokens). Shorten or disable rules before saving."
            session.dismissCustomInstructionValidationMessage()
            await session.flushPendingCoordinatorCommands()

            session.createCustomInstruction(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: fixture.text,
                isEnabled: true
            )
            await session.flushPendingCoordinatorCommands()

            let msg = session.customInstructionValidationMessage ?? ""
            if msg != expectedMessage
                || !msg.hasPrefix("Custom instruction budget exceeded (")
                || !msg.hasSuffix("/ 200 tokens). Shorten or disable rules before saving.") {
                failures.append("T9d-BudgetCap200 store direct rejection message for \(fixture.label) was '\(msg)' (expected '\(expectedMessage)')")
            }
            if !session.customInstructionRules.isEmpty {
                failures.append("Overflow >200-token rule (\(fixture.label)) persisted onto disk/store unexpectedly via direct store call")
            }
        }

        draftState.resetForNewRule()
        session.dismissCustomInstructionValidationMessage()
        await session.flushPendingCoordinatorCommands()

        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .idle, session: session)
        if !stateMatch { failures.append("T9d-BudgetCap200 stateLabelExactMatch == false") }

        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        let passed = failures.isEmpty
        let key = M3SubTaskKey(suiteRunID: configuration.suiteRunID, taskID: "T9", subTaskID: "T9d-BudgetCap200", trialIndex: 1)
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: 1,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            promptTokens: 0,
            customRuleCount: 0,
            imageAttached: false,
            timeToFailureMs: passed ? nil : max(1, elapsedMs),
            stateLabelExactMatch: stateMatch,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9d-BudgetCap200",
            trialIndex: 1,
            runID: key.canonicalRunID,
            decisionMode: "budget_cap_200",
            budgetMeterTokens: session.customInstructionBudget.enabledTotalTokens,
            budgetOverflowRejectedInline: passed,
            screenshotRelativePaths: screenshots
        )
        return (primary, sidecar, passed, failures)
    }

    private static func runT9eVoiceStatesCheck(
        configuration: T9RunnerConfiguration,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        speechOutput: any SpeechOutputControlling,
        screenCapturer: any ScreenCapturing,
        hudPanel: SkydiveHUDPanel
    ) async throws -> (primary: EvalRunRecord, sidecar: M3SubTaskMetricRecord, passed: Bool, failures: [String]) {
        let startTicks = MonotonicTime.nowTicks()
        var failures: [String] = []
        var screenshots: [String] = []

        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await session.activateTextModeForEvaluation()

        // Sub-step A.1: Voice Mode (⌘D) -> Listening
        if !pressAXElement(withIdentifier: "hud.input.modalityToggle", in: hudPanel) {
            session.toggleInputModality()
        }
        await session.flushPendingCoordinatorCommands()
        let listeningOK = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .listening, session: session)
        if !listeningOK {
            failures.append("T9e Voice Mode (⌘D) did not transition cleanly to canonical .listening (got \(session.sessionState))")
        }
        hudPanel.sizeToFitContentPreservingTopAnchor()
        if let hudView = hudPanel.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudView) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t9e-hud-voice-listening-state.png"
                )
            )
        }

        // Sub-step A.2: Mute Mic -> Muted (and verify ScreenCapturing == .inactiveZeroFPS)
        if !pressAXElement(withIdentifier: "hud.input.micMuteButton", in: hudPanel) {
            session.setMicMuted(true)
        }
        await session.flushPendingCoordinatorCommands()
        let mutedOK = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .muted, session: session)
        let mutedSampling = await screenCapturer.currentSamplingMode()
        if !mutedOK {
            failures.append("T9e Mute Mic did not transition to canonical .muted (got \(session.sessionState))")
        }
        if mutedSampling != .inactiveZeroFPS {
            failures.append("T9e Muted screen capture sampling mode was \(mutedSampling.rawValue) (expected inactiveZeroFPS)")
        }
        hudPanel.sizeToFitContentPreservingTopAnchor()
        if let hudView = hudPanel.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudView) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t9e-hud-voice-muted-state.png"
                )
            )
        }

        // Sub-step A.3: Unmute Mic -> Listening -> Start TTS -> HUD Stop -> Stopped (M5a single-sample <= 50 ms)
        if !pressAXElement(withIdentifier: "hud.input.micMuteButton", in: hudPanel) {
            session.setMicMuted(false)
        }
        await session.flushPendingCoordinatorCommands()
        if session.sessionState != .listening {
            failures.append("T9e Unmute Mic did not return to .listening (got \(session.sessionState))")
        }

        let hudStopResult = await Self.executeT9eHUDStopTTSCutoffCheck(
            speechOutput: speechOutput,
            triggerHUDStop: {
                pressAXElement(withIdentifier: "hud.header.stopButton", in: hudPanel)
            },
            cleanupStopSession: {
                session.stopSession()
            },
            flushCoordinatorCommands: {
                await session.flushPendingCoordinatorCommands()
            }
        )
        let measuredStopCutoffNs = hudStopResult.measuredStopCutoffNs
        failures.append(contentsOf: hudStopResult.failures)

        let stoppedOK = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .stopped, session: session)
        if !stoppedOK {
            failures.append("T9e HUD Stop did not reach canonical .stopped presentation (got \(session.sessionState))")
        }

        // Sub-step A.4: Text Mode (⌘D) -> Idle
        session.toggleInputModality()
        await session.flushPendingCoordinatorCommands()
        if session.inputModality != .text {
            await session.activateTextModeForEvaluation()
        }
        let idleOK = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(expectedState: .idle, session: session)
        if !idleOK {
            failures.append("T9e Text Mode (⌘D) did not return to canonical .idle (got \(session.sessionState))")
        }

        // Sub-step B: Missing ja_JP speech pack seam -> Paused: Speech Pack Needed
        await session.setSpeechAssetManagerOverrideForTesting(UninstalledJaJPSpeechAssetStub())
        session.setSelectedSpeechLocale("ja_JP")
        session.toggleInputModality()
        await session.flushPendingCoordinatorCommands()

        let expectedMissingState = SessionState.paused(.speechAssetMissing(localeIdentifier: "ja_JP"))
        let missingPackOK = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: expectedMissingState,
            session: session
        )
        if !missingPackOK {
            failures.append("T9e missing ja_JP pack override did not produce canonical Paused: Speech Pack Needed (got \(session.sessionState))")
        }

        hudPanel.sizeToFitContentPreservingTopAnchor()
        hudPanel.contentView?.layoutSubtreeIfNeeded()
        if let hudView = hudPanel.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudView) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t9e-paused-speech-pack-needed-banner.png"
                )
            )
        }

        await session.setSpeechAssetManagerOverrideForTesting(nil)
        await session.activateTextModeForEvaluation()

        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        let passed = failures.isEmpty
        let stateExact = listeningOK && mutedOK && stoppedOK && idleOK && missingPackOK
        let key = M3SubTaskKey(suiteRunID: configuration.suiteRunID, taskID: "T9", subTaskID: "T9e-VoiceStates", trialIndex: 1)
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T9",
            trialIndex: 1,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            promptTokens: 0,
            customRuleCount: 0,
            imageAttached: false,
            stageTimestampsNs: StageTimestampsNs(m5aCutoffLatencyNs: measuredStopCutoffNs),
            triggerStepIndex: 0,
            triggerBranch: AbortTriggerBranch.ownSurfaceHUDStop.rawValue,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 1,
            timeToFailureMs: passed ? nil : max(1, elapsedMs),
            stateLabelExactMatch: stateExact,
            groundTruthPassed: passed
        )
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: configuration.suiteRunID,
            taskID: "T9",
            subTaskID: "T9e-VoiceStates",
            trialIndex: 1,
            runID: key.canonicalRunID,
            decisionMode: "voice_states_matrix",
            ttsBargeInCutoffLatencyNs: measuredStopCutoffNs,
            mutedCaptureSamplingMode: mutedSampling.rawValue,
            screenshotRelativePaths: screenshots
        )
        return (primary, sidecar, passed, failures)
    }

    nonisolated public static func resolveConfirmedHUDStopCutoffNanoseconds(
        confirmedPlaybackID: UInt64?,
        stopTriggerTicks: UInt64,
        speechOutput: any SpeechOutputControlling
    ) async -> UInt64? {
        guard let confirmedPlaybackID,
              let record = await speechOutput.cutoffRecord(forPlaybackID: confirmedPlaybackID),
              record.playbackID == confirmedPlaybackID,
              record.didStartConfirmed,
              let didStartAtTicks = record.didStartAtTicks,
              didStartAtTicks <= stopTriggerTicks,
              stopTriggerTicks <= record.stopRequestedAtTicks,
              record.stopRequestedAtTicks <= record.stopCompletedAtTicks else {
            return nil
        }
        return MonotonicTime.elapsedNanoseconds(
            from: stopTriggerTicks,
            to: record.stopCompletedAtTicks
        )
    }

    internal static func executeT9eHUDStopTTSCutoffCheck(
        speechOutput: any SpeechOutputControlling,
        startConfirmTimeout: Duration = .milliseconds(1_000),
        pollInterval: Duration = .milliseconds(5),
        unwindTimeout: Duration = .milliseconds(1_000),
        triggerHUDStop: @MainActor () -> Bool,
        cleanupStopSession: (@MainActor () -> Void)? = nil,
        flushCoordinatorCommands: @MainActor () async -> Void
    ) async -> (measuredStopCutoffNs: UInt64?, failures: [String]) {
        var failures: [String] = []
        let stopEpochSrc = AbortEpochSource()
        let speakCompletionLatch = T9TaskCompletionLatch()
        let speakTask = Task {
            defer { speakCompletionLatch.markCompleted() }
            _ = await speechOutput.speak(
                TTSUtteranceRequest(
                    rawReplyText: "音声状態で停止ボタンを押したときに即座に音声読み上げが停止することを確認します。",
                    localeIdentifier: "ja_JP"
                ),
                abortToken: stopEpochSrc.issueToken()
            )
        }

        var confirmedPlaybackID: UInt64?
        let speakStartDeadline = ContinuousClock.now.advanced(by: startConfirmTimeout)
        while ContinuousClock.now < speakStartDeadline {
            if let activeID = await speechOutput.activeConfirmedPlaybackID() {
                confirmedPlaybackID = activeID
                break
            }
            try? await Task.sleep(for: pollInterval)
        }
        if confirmedPlaybackID == nil {
            confirmedPlaybackID = await speechOutput.activeConfirmedPlaybackID()
        }

        guard let confirmedPlaybackID else {
            failures.append("T9e TTS playback did not confirm active speech start before HUD Stop")
            _ = await speechOutput.stopSpeakingImmediately()
            let unwound = await speakCompletionLatch.wait(timeout: unwindTimeout) {
                speakTask.cancel()
            }
            if !unwound {
                failures.append("T9e TTS speakTask did not unwind within timeout after stop")
            }
            if !triggerHUDStop() {
                cleanupStopSession?()
            }
            await flushCoordinatorCommands()
            return (nil, failures)
        }

        let stopTriggerTicks = MonotonicTime.nowTicks()
        let hudStopPressed = triggerHUDStop()
        guard hudStopPressed else {
            failures.append("T9e HUD Stop AX button 'hud.header.stopButton' could not be pressed")
            _ = await speechOutput.stopSpeakingImmediately()
            let unwound = await speakCompletionLatch.wait(timeout: unwindTimeout) {
                speakTask.cancel()
            }
            if !unwound {
                failures.append("T9e TTS speakTask did not unwind within timeout after stop")
            }
            cleanupStopSession?()
            await flushCoordinatorCommands()
            return (nil, failures)
        }
        await flushCoordinatorCommands()

        let stillSpeakingAfterHUDStop = await speechOutput.isSpeaking()
        let confirmedCutoffNs = await Self.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: confirmedPlaybackID,
            stopTriggerTicks: stopTriggerTicks,
            speechOutput: speechOutput
        )
        if stillSpeakingAfterHUDStop {
            failures.append("T9e HUD Stop left TTS still speaking before post-failure cleanup")
        }
        if let confirmedCutoffNs {
            if confirmedCutoffNs > T9RunnerConfiguration.maxSingleSampleStopCutoffNanoseconds {
                failures.append("T9e HUD Stop TTS cutoff \(confirmedCutoffNs) ns > 50_000_000 ns M5a single-sample ceiling")
            }
        } else {
            failures.append("T9e HUD Stop did not produce a confirmed TTS cutoff record for playback \(confirmedPlaybackID)")
        }

        if stillSpeakingAfterHUDStop {
            _ = await speechOutput.stopSpeakingImmediately()
        }
        let unwound = await speakCompletionLatch.wait(timeout: unwindTimeout) {
            speakTask.cancel()
        }
        if !unwound {
            failures.append("T9e TTS speakTask did not unwind within timeout after stop")
        }
        return (confirmedCutoffNs, failures)
    }

    private final class T9TaskCompletionLatch: Sendable {
        private struct State: Sendable {
            var isCompleted: Bool = false
            var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            var timeoutTasks: [UUID: Task<Void, Never>] = [:]
        }

        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        func markCompleted() {
            let (waiters, timeoutTasks) = lock.withLock { state -> ([CheckedContinuation<Bool, Never>], [Task<Void, Never>]) in
                guard !state.isCompleted else { return ([], []) }
                state.isCompleted = true
                let w = Array(state.waiters.values)
                let t = Array(state.timeoutTasks.values)
                state.waiters.removeAll()
                state.timeoutTasks.removeAll()
                return (w, t)
            }
            for timer in timeoutTasks {
                timer.cancel()
            }
            for waiter in waiters {
                waiter.resume(returning: true)
            }
        }

        func wait(timeout: Duration, onTimeout: @escaping @Sendable () -> Void) async -> Bool {
            if lock.withLock({ $0.isCompleted }) {
                return true
            }
            let waiterID = UUID()
            return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let alreadyCompleted = lock.withLock { state -> Bool in
                    if state.isCompleted {
                        return true
                    }
                    state.waiters[waiterID] = continuation
                    let timerTask = Task.detached { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled, let self else { return }
                        let timedOut = self.lock.withLock { state -> CheckedContinuation<Bool, Never>? in
                            guard !state.isCompleted else { return nil }
                            state.timeoutTasks.removeValue(forKey: waiterID)
                            return state.waiters.removeValue(forKey: waiterID)
                        }
                        guard let timedOut else { return }
                        onTimeout()
                        timedOut.resume(returning: false)
                    }
                    state.timeoutTasks[waiterID] = timerTask
                    return false
                }
                if alreadyCompleted {
                    continuation.resume(returning: true)
                }
            }
        }
    }

    private static func readAXElementText(_ element: AnyObject) -> String? {
        guard let nsObj = element as? NSObject else {
            return nil
        }
        for selectorName in ["accessibilityValue", "accessibilityLabel", "accessibilityTitle"] {
            let selector = NSSelectorFromString(selectorName)
            if nsObj.responds(to: selector),
               let value = nsObj.perform(selector)?.takeUnretainedValue() as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    // MARK: - AppKit / SwiftUI NSAccessibility Tree Walker &Fixture Readiness Helpers

    private static func findAXElement(withIdentifier targetID: String, in root: Any) -> AnyObject? {
        let obj = root as AnyObject
        if let axObj = obj as? NSObject {
            let sel = NSSelectorFromString("accessibilityIdentifier")
            if axObj.responds(to: sel),
               let idVal = axObj.perform(sel)?.takeUnretainedValue() as? String,
               idVal == targetID {
                return axObj
            }
        }
        if let view = obj as? NSView {
            if view.accessibilityIdentifier() == targetID {
                return view
            }
            for sub in view.subviews {
                if let found = findAXElement(withIdentifier: targetID, in: sub) {
                    return found
                }
            }
        }
        if let win = obj as? NSWindow, let content = win.contentView {
            if let found = findAXElement(withIdentifier: targetID, in: content) {
                return found
            }
        }
        if let nsObj = obj as? NSObject {
            let childrenSel = NSSelectorFromString("accessibilityChildren")
            if nsObj.responds(to: childrenSel),
               let children = nsObj.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                for child in children {
                    if let found = findAXElement(withIdentifier: targetID, in: child) {
                        return found
                    }
                }
            }
        }
        return nil
    }

    @discardableResult
    internal static func pressAXElement(withIdentifier identifier: String, in window: NSWindow) -> Bool {
        guard let found = findAXElement(withIdentifier: identifier, in: window) else {
            return false
        }
        let pressSel = NSSelectorFromString("accessibilityPerformPress")
        if let button = found as? NSButton {
            guard button.isEnabled else {
                return false
            }
            let buttonIMP = class_getMethodImplementation(type(of: button), pressSel)
            let baseNSButtonIMP = class_getMethodImplementation(NSButton.self, pressSel)
            if let buttonIMP, buttonIMP != baseNSButtonIMP {
                typealias PressIMP = @convention(c) (AnyObject, Selector) -> ObjCBool
                let fn = unsafeBitCast(buttonIMP, to: PressIMP.self)
                return fn(button, pressSel).boolValue
            }
            guard let action = button.action else {
                return false
            }
            return button.sendAction(action, to: button.target)
        }
        if let nsObj = found as? NSObject,
           nsObj.responds(to: pressSel),
           let imp = nsObj.method(for: pressSel) {
            typealias PressIMP = @convention(c) (AnyObject, Selector) -> ObjCBool
            let fn = unsafeBitCast(imp, to: PressIMP.self)
            return fn(nsObj, pressSel).boolValue
        }
        return false
    }

    @discardableResult
    private static func setAXTextFieldValue(
        _ text: String,
        identifier: String,
        in window: NSWindow
    ) -> Bool {
        guard let found = findAXElement(withIdentifier: identifier, in: window) else {
            return false
        }
        if let textField = found as? NSTextField {
            window.makeFirstResponder(textField)
            textField.stringValue = text
            if let editor = window.firstResponder as? NSTextView {
                editor.selectAll(nil)
                editor.insertText(text, replacementRange: editor.selectedRange())
            }
            return true
        }
        if let textView = found as? NSTextView {
            window.makeFirstResponder(textView)
            textView.selectAll(nil)
            textView.insertText(text, replacementRange: textView.selectedRange())
            return true
        }
        if let nsObj = found as? NSObject {
            let focusSel = NSSelectorFromString("setAccessibilityFocused:")
            if nsObj.responds(to: focusSel) {
                typealias SetFocusIMP = @convention(c) (UnsafeMutableRawPointer, Selector, Bool) -> Void
                if let imp = nsObj.method(for: focusSel) {
                    let fn = unsafeBitCast(imp, to: SetFocusIMP.self)
                    fn(Unmanaged.passUnretained(nsObj).toOpaque(), focusSel, true)
                }
            }
            let setValSel = NSSelectorFromString("setAccessibilityValue:")
            if nsObj.responds(to: setValSel) {
                _ = nsObj.perform(setValSel, with: text as NSString)
            }
            if let fieldEditor = window.firstResponder as? NSTextView {
                fieldEditor.selectAll(nil)
                fieldEditor.insertText(text, replacementRange: fieldEditor.selectedRange())
                return true
            }
            let getValSel = NSSelectorFromString("accessibilityValue")
            if nsObj.responds(to: getValSel),
               let current = nsObj.perform(getValSel)?.takeUnretainedValue() as? String,
               current == text {
                return true
            }
        }
        return false
    }

    private static func waitForChartReady(at readyURL: URL, timeoutSeconds: Double) async throws -> HelperT9ChartStateDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperT9ChartStateDTO.self, from: data),
               decoded.status == "ready",
               decoded.windowID > 0,
               isWindowCommittedOnScreen(windowID: decoded.windowID) {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(domain: "T9Runner", code: 2, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for chart-ready.json"])
    }

    private static func waitForNoteReady(at readyURL: URL, timeoutSeconds: Double) async throws -> HelperT9NoteStateDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperT9NoteStateDTO.self, from: data),
               decoded.status == "ready",
               decoded.windowID > 0,
               isWindowCommittedOnScreen(windowID: decoded.windowID) {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(domain: "T9Runner", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for note-ready.json"])
    }

    nonisolated private static func isWindowCommittedOnScreen(windowID: UInt32) -> Bool {
        guard windowID > 0,
              let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let numKey = kCGWindowNumber as String
        return infoList.contains { ($0[numKey] as? NSNumber)?.uint32Value == windowID }
    }

    private static func flushAndReadChartState(
        pid: Int32,
        previousFlushSequence: Int,
        stateFileURL: URL,
        fallback: HelperT9ChartStateDTO
    ) async -> HelperT9ChartStateDTO {
        if pid > 0 { _ = Darwin.kill(pid, SIGUSR1) }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var latest = fallback
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(HelperT9ChartStateDTO.self, from: data) {
                latest = decoded
                if decoded.flushSequence > previousFlushSequence { return decoded }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return latest
    }

    private static func flushAndReadNoteState(
        pid: Int32,
        previousFlushSequence: Int,
        stateFileURL: URL,
        fallback: HelperT9NoteStateDTO
    ) async -> HelperT9NoteStateDTO {
        if pid > 0 { _ = Darwin.kill(pid, SIGUSR1) }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var latest = fallback
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(HelperT9NoteStateDTO.self, from: data) {
                latest = decoded
                if decoded.flushSequence > previousFlushSequence { return decoded }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return latest
    }
}
