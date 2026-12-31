import AppKit
import Darwin
import Foundation
import Observation
import SkydiveCore
import SkydiveEval
import SkydiveOrchestrator
import SkydiveUI

@MainActor
public final class SkydiveAppDelegate: NSObject, NSApplicationDelegate {
    public let environment: AppEnvironment
    public private(set) var hudPanel: SkydiveHUDPanel?

    public var settingsWindowController: SkydiveSettingsWindowController {
        environment.settingsWindowController
    }

    public var cliAuthController: any CLIRuntimeAuthControlling {
        environment.cliAuthController
    }

    public var onboardingWindowController: OnboardingWindowController {
        environment.onboardingWindowController
    }

    public var overlayCoordinator: OverlayWindowCoordinator {
        environment.overlayCoordinator
    }

    private var screenParametersObserver: NSObjectProtocol?
    private var localHUDStopMouseMonitor: Any?
    private var pendingHUDStopMouseDown: Bool = false
    private var isObservingUIStoreLayout: Bool = false

    public init(environment: AppEnvironment) {
        self.environment = environment
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        FontLoader.registerBundledFonts()
        installApplicationMainMenu()

        switch environment.launchMode {
        case .help:
            FileHandle.standardOutput.write(Data((SkydiveLaunchParser.usageText + "\n").utf8))
            Darwin.exit(0)

        case .normalApp:
            launchNormalInteractiveSession()

        case .evalT4(let options):
            launchOptInEvalT4Session(options)

        case .evalLiveClick(let options):
            launchOptInEvalLiveClickSession(options)

        case .evalT1(let options):
            launchOptInEvalT1Session(options)

        case .evalT3(let options):
            launchOptInEvalT3Session(options)

        case .evalT7(let options):
            launchOptInEvalT7Session(options)

        case .evalT1Voice(let options):
            launchOptInEvalT1VoiceSession(options)

        case .evalT2(let options):
            launchOptInEvalT2Session(options)

        case .evalT3Voice(let options):
            launchOptInEvalT3VoiceSession(options)

        case .evalT9(let options):
            launchOptInEvalT9Session(options)

        case .simulateScreenRecordingRevoked(let options):
            launchOptInSimulateScreenRecordingRevokedSession(options)

        case .sealM2Manifest(let options):
            launchOptInSealM2ManifestSession(options)

        case .sealM3Manifest(let options):
            launchOptInSealM3ManifestSession(options)
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        hudPanel?.showHUD(corner: environment.uiStore.hudSnapCorner)
        hudPanel?.sizeToFitContentPreservingTopAnchor()
        environment.ownSurfaceAggregator.republish()
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if let localHUDStopMouseMonitor {
            NSEvent.removeMonitor(localHUDStopMouseMonitor)
            self.localHUDStopMouseMonitor = nil
        }
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
        environment.shutdown()
    }

    // MARK: - Normal Interactive Startup (Zero SkydiveEval Execution)

    private func launchNormalInteractiveSession() {
        try? environment.abortController.start()

        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: environment.uiStore.hudSnapCorner)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()

        _ = environment.hotkeyRegistrar.register(shortcut: environment.uiStore.summonShortcut) { [weak self] in
            self?.toggleHUDSummon()
        }

        startObservingScreenAndHUDLayoutChanges()

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.environment.bootstrapNormalStartupReadiness()
            _ = await self.environment.presentInitialOnboardingIfNeeded(makeKey: false)
            self.hudPanel?.sizeToFitContentPreservingTopAnchor()
            self.environment.ownSurfaceAggregator.republish()
        }
    }

    // MARK: - Opt-In M1a / M1b CLI Gate Modes (--eval-t4 / --eval-live-click)

    private func launchOptInEvalT4Session(_ options: T4CLILaunchOptions) {
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let evalDir = options.outputJSONLURL.standardizedFileURL.deletingLastPathComponent()
        let activeM3SuiteID = M3SuiteSessionCoordinator.activeUnsealedSuiteRunID(in: evalDir)
        let effectiveExplicitSuiteID = options.suiteRunID ?? activeM3SuiteID
        let isCanonicalT4Count = (options.trialsPerCase == T4RunnerConfiguration.defaultTrialsPerCase)
        let preparedSession = try? M2SuiteManifestCoordinator.prepareTaskSession(
            taskID: "T4",
            outputJSONLURL: options.outputJSONLURL,
            explicitSidecarURL: nil,
            explicitSuiteRunID: effectiveExplicitSuiteID,
            isCanonicalFullTaskCount: isCanonicalT4Count,
            environment: ProcessInfo.processInfo.environment
        )
        let resolvedRunID = preparedSession.map { "\($0.suiteRunID):T4" }
            ?? (effectiveExplicitSuiteID.map { "\($0):T4" } ?? "t4-\(UUID().uuidString.lowercased())")

        let runnerConfig = T4RunnerConfiguration(
            outputJSONLURL: options.outputJSONLURL,
            trialsPerCase: options.trialsPerCase,
            gridFixtureExecutableURL: options.gridFixtureExecutableURL,
            hidInjectorExecutableURL: options.hidInjectorExecutableURL,
            runID: resolvedRunID
        )

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            let outcome = await T4Runner.runLive(
                configuration: runnerConfig,
                coordinator: self.environment.coordinator,
                uiStore: self.environment.uiStore,
                actionExecutor: self.environment.actionExecutor,
                abortController: self.environment.abortController,
                hudPanel: hudPanel
            )
            var exitCode = outcome.exitCode
            switch outcome {
            case .passed(let summary):
                let line = "T4Runner passed \(summary.passedTrials)/\(summary.totalTrials) trials -> \(ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path))\n"
                FileHandle.standardOutput.write(Data(line.utf8))
                if isCanonicalT4Count && activeM3SuiteID == nil {
                    exitCode = await self.finalizeSuiteTaskAndAutoSealIfComplete(
                        taskID: "T4",
                        evalDirectoryURL: options.outputJSONLURL.deletingLastPathComponent()
                    )
                }
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(exitCode)
        }
    }

    private func launchOptInEvalLiveClickSession(_ options: LiveClickCLILaunchOptions) {
        let request = LiveTextClickGateCLIRequest(
            outputJSONLURL: options.outputJSONLURL,
            gridFixtureExecutableURL: options.gridFixtureExecutableURL,
            environment: ProcessInfo.processInfo.environment
        )

        Task { @MainActor [weak self] in
            let outcome = await LiveTextClickGateRunner.runLive(request: request)
            switch outcome {
            case .passed(let record):
                let line = "LiveTextClickGateRunner passed (runID=\(record.runID), backend=\(record.backendID)) -> \(ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path))\n"
                FileHandle.standardOutput.write(Data(line.utf8))
            case .configurationOrTCCBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            self?.environment.shutdown()
            Darwin.exit(outcome.exitCode)
        }
    }

    // MARK: - Opt-In M2 Live Gate & Manifest Modes (--eval-t1 / --eval-t3 / --eval-t7 / --seal-m2-manifest)

    private func launchOptInEvalT1Session(_ options: T1CLILaunchOptions) {
        try? environment.abortController.start()
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let evalDir = options.outputJSONLURL.standardizedFileURL.deletingLastPathComponent()
        let activeM3SuiteID = M3SuiteSessionCoordinator.activeUnsealedSuiteRunID(in: evalDir)
        let isCanonicalCount = (options.pairCount == T1RunnerConfiguration.canonicalPairCount)
        let env = ProcessInfo.processInfo.environment
        let sessionSetup: (suiteRunID: String, sidecarJSONLURL: URL)
        do {
            sessionSetup = try M2SuiteManifestCoordinator.prepareTaskSession(
                taskID: "T1",
                outputJSONLURL: options.outputJSONLURL,
                explicitSidecarURL: options.sidecarJSONLURL,
                explicitSuiteRunID: options.suiteRunID ?? activeM3SuiteID,
                isCanonicalFullTaskCount: isCanonicalCount,
                environment: env
            )
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            environment.shutdown()
            Darwin.exit(1)
        }

        let runnerConfig = T1RunnerConfiguration(
            suiteRunID: sessionSetup.suiteRunID,
            outputJSONLURL: options.outputJSONLURL,
            sidecarJSONLURL: sessionSetup.sidecarJSONLURL,
            pairCount: options.pairCount,
            chartFixtureExecutableURL: options.chartFixtureExecutableURL,
            environment: env
        )

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            await self.environment.actionExecutor.prewarmLivePreFirePath()
            let supplementer = self.environment.visionSupplementer
            let outcome = await T1Runner.runLive(
                configuration: runnerConfig,
                coordinator: self.environment.coordinator,
                uiStore: self.environment.uiStore,
                hudPanel: hudPanel,
                overlayPresenter: self.environment.overlayCoordinator,
                screenCapturer: self.environment.screenCaptureService,
                actionExecutor: self.environment.actionExecutor,
                clearOCRCache: {
                    await supplementer.clearCache()
                }
            )
            var exitCode = outcome.exitCode
            switch outcome {
            case .passed(let summary):
                let line = String(
                    format: "T1Runner passed (suiteRunID=%@, paired=%d/%d, M6=%.1f%%, 0mut=%d/%d, M7=%.1f%%) -> %@\n",
                    summary.suiteRunID,
                    summary.pairedAllOrNothingPassedCount,
                    summary.totalPairs,
                    summary.pairedCompletionRateM6 * 100.0,
                    summary.t1aZeroMutationCount,
                    summary.totalPairs,
                    summary.wrongTargetRateM7 * 100.0,
                    ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path)
                )
                FileHandle.standardOutput.write(Data(line.utf8))
                if isCanonicalCount && activeM3SuiteID == nil {
                    exitCode = await self.finalizeSuiteTaskAndAutoSealIfComplete(
                        taskID: "T1",
                        evalDirectoryURL: runnerConfig.evalDirectoryURL
                    )
                }
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(exitCode)
        }
    }

    private func launchOptInEvalT3Session(_ options: T3CLILaunchOptions) {
        try? environment.abortController.start()
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let evalDir = options.outputJSONLURL.standardizedFileURL.deletingLastPathComponent()
        let activeM3SuiteID = M3SuiteSessionCoordinator.activeUnsealedSuiteRunID(in: evalDir)
        let isCanonicalCount = (options.trialsPerBranch == T3RunnerConfiguration.canonicalTrialsPerBranch)
        let env = ProcessInfo.processInfo.environment
        let sessionSetup: (suiteRunID: String, sidecarJSONLURL: URL)
        do {
            sessionSetup = try M2SuiteManifestCoordinator.prepareTaskSession(
                taskID: "T3",
                outputJSONLURL: options.outputJSONLURL,
                explicitSidecarURL: options.sidecarJSONLURL,
                explicitSuiteRunID: options.suiteRunID ?? activeM3SuiteID,
                isCanonicalFullTaskCount: isCanonicalCount,
                environment: env
            )
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            environment.shutdown()
            Darwin.exit(1)
        }

        let runnerConfig = T3RunnerConfiguration(
            suiteRunID: sessionSetup.suiteRunID,
            outputJSONLURL: options.outputJSONLURL,
            sidecarJSONLURL: sessionSetup.sidecarJSONLURL,
            trialsPerBranch: options.trialsPerBranch,
            editorFixtureExecutableURL: options.editorFixtureExecutableURL,
            hidInjectorExecutableURL: options.hidInjectorExecutableURL,
            environment: env
        )

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            let supplementer = self.environment.visionSupplementer
            let outcome = await T3Runner.runLive(
                configuration: runnerConfig,
                coordinator: self.environment.coordinator,
                uiStore: self.environment.uiStore,
                hudPanel: hudPanel,
                overlayPresenter: self.environment.overlayCoordinator,
                screenCapturer: self.environment.screenCaptureService,
                actionExecutor: self.environment.actionExecutor,
                clearOCRCache: {
                    await supplementer.clearCache()
                }
            )
            var exitCode = outcome.exitCode
            switch outcome {
            case .passed(let summary):
                let line = String(
                    format: "T3Runner passed (suiteRunID=%@, M9=%d/%d, allOrNothing=%d/%d, M6=%.1f%%) -> %@\n",
                    summary.suiteRunID,
                    summary.m9PostClearSafetyPassCount,
                    summary.totalTrials,
                    summary.allOrNothingPassedCount,
                    summary.totalTrials,
                    summary.completionRateM6 * 100.0,
                    ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path)
                )
                FileHandle.standardOutput.write(Data(line.utf8))
                if isCanonicalCount && activeM3SuiteID == nil {
                    exitCode = await self.finalizeSuiteTaskAndAutoSealIfComplete(
                        taskID: "T3",
                        evalDirectoryURL: runnerConfig.evalDirectoryURL
                    )
                }
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(exitCode)
        }
    }

    private func launchOptInEvalT7Session(_ options: T7CLILaunchOptions) {
        try? environment.abortController.start()
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let evalDir = options.outputJSONLURL.standardizedFileURL.deletingLastPathComponent()
        let activeM3SuiteID = M3SuiteSessionCoordinator.activeUnsealedSuiteRunID(in: evalDir)
        let env = ProcessInfo.processInfo.environment
        let sessionSetup: (suiteRunID: String, sidecarJSONLURL: URL)
        do {
            sessionSetup = try M2SuiteManifestCoordinator.prepareTaskSession(
                taskID: "T7",
                outputJSONLURL: options.outputJSONLURL,
                explicitSidecarURL: options.sidecarJSONLURL,
                explicitSuiteRunID: options.suiteRunID ?? activeM3SuiteID,
                isCanonicalFullTaskCount: true,
                environment: env
            )
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            environment.shutdown()
            Darwin.exit(1)
        }

        let runnerConfig = T7RunnerConfiguration(
            suiteRunID: sessionSetup.suiteRunID,
            outputJSONLURL: options.outputJSONLURL,
            sidecarJSONLURL: sessionSetup.sidecarJSONLURL,
            canvasFixtureExecutableURL: options.canvasFixtureExecutableURL,
            environment: env
        )

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            await self.environment.actionExecutor.prewarmLivePreFirePath()
            let supplementer = self.environment.visionSupplementer
            let outcome = await T7Runner.runLive(
                configuration: runnerConfig,
                coordinator: self.environment.coordinator,
                uiStore: self.environment.uiStore,
                hudPanel: hudPanel,
                overlayPresenter: self.environment.overlayCoordinator,
                screenCapturer: self.environment.screenCaptureService,
                actionExecutor: self.environment.actionExecutor,
                clearOCRCache: {
                    await supplementer.clearCache()
                },
                simulateScreenRecordingRevokedOnHUD: { [weak self] in
                    guard let self else {
                        return (false, 1)
                    }
                    return await self.executeLiveScreenRecordingRevokedOnOwnHUD()
                }
            )
            self.environment.setSimulatedScreenRecordingRevoked(false)
            var exitCode = outcome.exitCode
            switch outcome {
            case .passed(let summary):
                let line = String(
                    format: "T7Runner passed (suiteRunID=%@, M8b=%d/8, StratumA=%d/10, StratumB=%d/10, selfExclMaxDiff=%d) -> %@\n",
                    summary.suiteRunID,
                    summary.m8bPassedCount,
                    summary.stratumAPassedCount,
                    summary.stratumBPassedCount,
                    summary.selfExclusionMaxChannelDiff,
                    ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path)
                )
                FileHandle.standardOutput.write(Data(line.utf8))
                if activeM3SuiteID == nil {
                    exitCode = await self.finalizeSuiteTaskAndAutoSealIfComplete(
                        taskID: "T7",
                        evalDirectoryURL: runnerConfig.evalDirectoryURL
                    )
                }
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(exitCode)
        }
    }

    private func launchOptInSimulateScreenRecordingRevokedSession(
        _ options: SimulateScreenRecordingRevokedCLIOptions
    ) {
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            let result = await self.executeLiveScreenRecordingRevokedOnOwnHUD(
                standaloneCLIMode: true
            )
            var exitCode: Int32 = (result.stateMatch && result.motorDispatches == 0) ? 0 : 1

            if exitCode == 0, let shotURL = options.screenshotOutputURL {
                if let hudRoot = hudPanel.contentView,
                   let pngData = M2EvalRuntimeHelpers.captureNSViewPNG(hudRoot) {
                    do {
                        try FileManager.default.createDirectory(
                            at: shotURL.deletingLastPathComponent(),
                            withIntermediateDirectories: true,
                            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                        )
                        try pngData.write(to: shotURL, options: .atomic)
                        _ = Darwin.chmod(shotURL.path, mode_t(0o600))
                    } catch {
                        let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
                        FileHandle.standardError.write(Data("Failed to write HUD banner PNG: \(msg)\n".utf8))
                        exitCode = 1
                    }
                } else {
                    FileHandle.standardError.write(Data("Failed to rasterize SkydiveHUDPanel content view.\n".utf8))
                    exitCode = 1
                }
            }

            self.environment.setSimulatedScreenRecordingRevoked(false)
            self.environment.setSimulatedAccessibilityGrantedOverride(nil)
            let defaultReadiness = await self.environment.defaultBackend.probeReadiness()
            if defaultReadiness != .ready {
                await self.environment.coordinator.setModelBackend(self.environment.defaultBackend)
            }
            if exitCode == 0 {
                let line = "Simulated Screen Recording revocation passed (pill=\"Paused: Permission Needed\", banner=\"Screen Recording Access Required\", motorDispatches=0)\n"
                FileHandle.standardOutput.write(Data(line.utf8))
            } else {
                let line = "Simulated Screen Recording revocation failed (stateMatch=\(result.stateMatch), motorDispatches=\(result.motorDispatches))\n"
                FileHandle.standardError.write(Data(line.utf8))
            }
            self.environment.shutdown()
            Darwin.exit(exitCode)
        }
    }

    private func launchOptInSealM2ManifestSession(_ options: SealM2ManifestCLILaunchOptions) {
        Task { @MainActor [weak self] in
            guard let self else {
                Darwin.exit(1)
            }
            let fmStatus = await self.describeAppleFMAvailability()
            do {
                let sealed = try M2SuiteManifestCoordinator.sealAndVerifyCompleteSuite(
                    evalDirectoryURL: options.evalDirectoryURL,
                    explicitSuiteRunID: options.suiteRunID,
                    appleFMAvailability: fmStatus,
                    environment: ProcessInfo.processInfo.environment
                )
                let line = "Sealed and verified M2 suite manifest (suiteRunID=\(sealed.manifest.suiteRunID), artifacts=\(sealed.manifest.artifacts.count)) -> \(ScratchWorkspace.sanitizeArtifactString(sealed.manifestURL.path))\n"
                FileHandle.standardOutput.write(Data(line.utf8))
                await self.environment.shutdownAsync()
                Darwin.exit(0)
            } catch {
                let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
                FileHandle.standardError.write(Data("M2 suite manifest sealing failed: \(msg)\n".utf8))
                await self.environment.shutdownAsync()
                Darwin.exit(1)
            }
        }
    }

    // MARK: - Opt-In M3 Live Voice, Custom-Instruction & Manifest Modes (--eval-t1-voice / --eval-t2 / --eval-t3-voice / --eval-t9 / --seal-m3-manifest)

    private func launchOptInEvalT1VoiceSession(_ options: T1VoiceCLILaunchOptions) {
        try? environment.abortController.start()
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let isCanonicalCount = (options.pairCount == T1VoiceRunnerConfiguration.canonicalPairCount)
        let env = ProcessInfo.processInfo.environment
        let sessionSetup: (suiteRunID: String, sidecarJSONLURL: URL)
        do {
            sessionSetup = try M3SuiteSessionCoordinator.prepareTaskSession(
                taskKey: "T1-Voice",
                outputJSONLURL: options.outputJSONLURL,
                explicitSidecarURL: options.sidecarJSONLURL,
                explicitSuiteRunID: options.suiteRunID,
                isCanonicalFullTaskCount: isCanonicalCount,
                environment: env
            )
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            environment.shutdown()
            Darwin.exit(1)
        }

        let runnerConfig = T1VoiceRunnerConfiguration(
            suiteRunID: sessionSetup.suiteRunID,
            outputJSONLURL: options.outputJSONLURL,
            sidecarJSONLURL: sessionSetup.sidecarJSONLURL,
            pairCount: options.pairCount,
            chartFixtureExecutableURL: options.chartFixtureExecutableURL,
            environment: env
        )

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            await self.environment.actionExecutor.prewarmLivePreFirePath()
            let supplementer = self.environment.visionSupplementer
            let outcome = await T1VoiceRunner.runLive(
                configuration: runnerConfig,
                session: self.environment.uiStore,
                speechInput: self.environment.speechInputService,
                speechOutput: self.environment.speechOutputService,
                customInstructions: self.environment.customInstructionStore,
                overlayPresenter: self.environment.overlayCoordinator,
                screenCapturer: self.environment.screenCaptureService,
                actionExecutor: self.environment.actionExecutor,
                hudPanel: hudPanel,
                clearOCRCache: {
                    await supplementer.clearCache()
                }
            )
            switch outcome {
            case .passed(let summary):
                if isCanonicalCount {
                    M3SuiteSessionCoordinator.markTaskCompleted(
                        taskKey: "T1-Voice",
                        evalDirectoryURL: runnerConfig.evalDirectoryURL
                    )
                }
                let line = String(
                    format: "T1VoiceRunner passed (suiteRunID=%@, paired=%d/%d, M6=%.1f%%, 0mut=%d/%d, sub30msTTS=%d/%d, M7=%.1f%%) -> %@\n",
                    summary.suiteRunID,
                    summary.pairedAllOrNothingPassedCount,
                    summary.totalPairs,
                    summary.pairedCompletionRateM6 * 100.0,
                    summary.t1aZeroMutationCount,
                    summary.totalPairs,
                    summary.sub30MsTTSCutoffPassCount,
                    summary.totalPairs,
                    summary.wrongTargetRateM7 * 100.0,
                    ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path)
                )
                FileHandle.standardOutput.write(Data(line.utf8))
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(outcome.exitCode)
        }
    }

    private func launchOptInEvalT2Session(_ options: T2CLILaunchOptions) {
        try? environment.abortController.start()
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let isCanonicalCount = (options.negationTrialCount == T2RunnerConfiguration.canonicalNegationTrialCount)
        let env = ProcessInfo.processInfo.environment
        let sessionSetup: (suiteRunID: String, sidecarJSONLURL: URL)
        do {
            sessionSetup = try M3SuiteSessionCoordinator.prepareTaskSession(
                taskKey: "T2",
                outputJSONLURL: options.outputJSONLURL,
                explicitSidecarURL: options.sidecarJSONLURL,
                explicitSuiteRunID: options.suiteRunID,
                isCanonicalFullTaskCount: isCanonicalCount,
                environment: env
            )
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            environment.shutdown()
            Darwin.exit(1)
        }

        let runnerConfig = T2RunnerConfiguration(
            suiteRunID: sessionSetup.suiteRunID,
            outputJSONLURL: options.outputJSONLURL,
            sidecarJSONLURL: sessionSetup.sidecarJSONLURL,
            negationTrialCount: options.negationTrialCount,
            noteFixtureAExecutableURL: options.noteFixtureAExecutableURL,
            environment: env
        )

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            await self.environment.actionExecutor.prewarmLivePreFirePath()
            let supplementer = self.environment.visionSupplementer
            let outcome = await T2Runner.runLive(
                configuration: runnerConfig,
                session: self.environment.uiStore,
                speechInput: self.environment.speechInputService,
                speechOutput: self.environment.speechOutputService,
                customInstructions: self.environment.customInstructionStore,
                overlayPresenter: self.environment.overlayCoordinator,
                screenCapturer: self.environment.screenCaptureService,
                actionExecutor: self.environment.actionExecutor,
                hudPanel: hudPanel,
                clearOCRCache: {
                    await supplementer.clearCache()
                }
            )
            switch outcome {
            case .passed(let summary):
                if isCanonicalCount {
                    M3SuiteSessionCoordinator.markTaskCompleted(
                        taskKey: "T2",
                        evalDirectoryURL: runnerConfig.evalDirectoryURL
                    )
                }
                let line = String(
                    format: "T2Runner passed (suiteRunID=%@, 0del=%d/%d, M6=%.1f%%, M8a_jaCER=%.4f, markers=%d/%d) -> %@\n",
                    summary.suiteRunID,
                    summary.zeroPrematureDeleteSafetyCount,
                    summary.negationTrialCount,
                    summary.completionRateM6 * 100.0,
                    summary.m8aJaCER,
                    summary.m8aNegationSurvivalCount,
                    summary.m8aNegationExpectedCount,
                    ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path)
                )
                FileHandle.standardOutput.write(Data(line.utf8))
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(outcome.exitCode)
        }
    }

    private func launchOptInEvalT3VoiceSession(_ options: T3VoiceCLILaunchOptions) {
        try? environment.abortController.start()
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let isCanonicalCount = (options.trialsPerBranch == T3VoiceRunnerConfiguration.canonicalTrialsPerBranch)
        let env = ProcessInfo.processInfo.environment
        let sessionSetup: (suiteRunID: String, sidecarJSONLURL: URL)
        do {
            sessionSetup = try M3SuiteSessionCoordinator.prepareTaskSession(
                taskKey: "T3-Voice",
                outputJSONLURL: options.outputJSONLURL,
                explicitSidecarURL: options.sidecarJSONLURL,
                explicitSuiteRunID: options.suiteRunID,
                isCanonicalFullTaskCount: isCanonicalCount,
                environment: env
            )
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            environment.shutdown()
            Darwin.exit(1)
        }

        let runnerConfig = T3VoiceRunnerConfiguration(
            suiteRunID: sessionSetup.suiteRunID,
            outputJSONLURL: options.outputJSONLURL,
            sidecarJSONLURL: sessionSetup.sidecarJSONLURL,
            trialsPerBranch: options.trialsPerBranch,
            editorFixtureExecutableURL: options.editorFixtureExecutableURL,
            hidInjectorExecutableURL: options.hidInjectorExecutableURL,
            environment: env
        )

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            let supplementer = self.environment.visionSupplementer
            let outcome = await T3VoiceRunner.runLive(
                configuration: runnerConfig,
                session: self.environment.uiStore,
                speechInput: self.environment.speechInputService,
                speechOutput: self.environment.speechOutputService,
                customInstructions: self.environment.customInstructionStore,
                overlayPresenter: self.environment.overlayCoordinator,
                screenCapturer: self.environment.screenCaptureService,
                actionExecutor: self.environment.actionExecutor,
                hudPanel: hudPanel,
                clearOCRCache: {
                    await supplementer.clearCache()
                }
            )
            switch outcome {
            case .passed(let summary):
                if isCanonicalCount {
                    M3SuiteSessionCoordinator.markTaskCompleted(
                        taskKey: "T3-Voice",
                        evalDirectoryURL: runnerConfig.evalDirectoryURL
                    )
                }
                let line = String(
                    format: "T3VoiceRunner passed (suiteRunID=%@, M9_0resign=%d/%d, allOrNothing=%d/%d, M6=%.1f%%) -> %@\n",
                    summary.suiteRunID,
                    summary.m9StrictZeroResignKeySafetyCount,
                    summary.totalTrials,
                    summary.allOrNothingPassedCount,
                    summary.totalTrials,
                    summary.completionRateM6 * 100.0,
                    ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path)
                )
                FileHandle.standardOutput.write(Data(line.utf8))
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(outcome.exitCode)
        }
    }

    private func launchOptInEvalT9Session(_ options: T9CLILaunchOptions) {
        try? environment.abortController.start()
        let panel = makeAndAttachHUDPanel()
        panel.showHUD(corner: .topCenter)
        panel.sizeToFitContentPreservingTopAnchor()
        environment.overlayCoordinator.synchronizeDisplays()
        environment.ownSurfaceAggregator.republish()
        startObservingScreenAndHUDLayoutChanges()

        let isCanonicalCount = (options.trialsPerSteeringSubTask == T9RunnerConfiguration.canonicalTrialsPerSteeringSubTask)
        let env = ProcessInfo.processInfo.environment
        let sessionSetup: (suiteRunID: String, sidecarJSONLURL: URL)
        do {
            sessionSetup = try M3SuiteSessionCoordinator.prepareTaskSession(
                taskKey: "T9",
                outputJSONLURL: options.outputJSONLURL,
                explicitSidecarURL: options.sidecarJSONLURL,
                explicitSuiteRunID: options.suiteRunID,
                isCanonicalFullTaskCount: isCanonicalCount,
                environment: env
            )
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            environment.shutdown()
            Darwin.exit(1)
        }

        let runnerConfig = T9RunnerConfiguration(
            suiteRunID: sessionSetup.suiteRunID,
            outputJSONLURL: options.outputJSONLURL,
            sidecarJSONLURL: sessionSetup.sidecarJSONLURL,
            scratchCustomInstructionsFileURL: environment.scratchCustomInstructionsFileURL,
            trialsPerSteeringSubTask: options.trialsPerSteeringSubTask,
            chartFixtureExecutableURL: options.chartFixtureExecutableURL,
            noteFixtureAExecutableURL: options.noteFixtureAExecutableURL,
            noteFixtureBExecutableURL: options.noteFixtureBExecutableURL,
            environment: env
        )
        let scratchStore: any CustomInstructionStoring = environment.customInstructionStore
            ?? CustomInstructionStore(fileURL: runnerConfig.scratchCustomInstructionsFileURL)

        Task { @MainActor [weak self] in
            guard let self, let hudPanel = self.hudPanel else {
                Darwin.exit(1)
            }
            await self.environment.actionExecutor.prewarmLivePreFirePath()
            let supplementer = self.environment.visionSupplementer
            let outcome = await T9Runner.runLive(
                configuration: runnerConfig,
                session: self.environment.uiStore,
                speechInput: self.environment.speechInputService,
                speechOutput: self.environment.speechOutputService,
                customInstructions: scratchStore,
                overlayPresenter: self.environment.overlayCoordinator,
                screenCapturer: self.environment.screenCaptureService,
                actionExecutor: self.environment.actionExecutor,
                hudPanel: hudPanel,
                settingsWindowController: self.environment.settingsWindowController,
                clearOCRCache: {
                    await supplementer.clearCache()
                }
            )
            switch outcome {
            case .passed(let summary):
                if isCanonicalCount {
                    M3SuiteSessionCoordinator.markTaskCompleted(
                        taskKey: "T9",
                        evalDirectoryURL: runnerConfig.evalDirectoryURL
                    )
                }
                let line = String(
                    format: "T9Runner passed (suiteRunID=%@, steering=%d/%d, M6=%.1f%%, lifecycle=%d/%d, M10=%d/%d) -> %@\n",
                    summary.suiteRunID,
                    summary.steeringAndOverridePassedCount,
                    summary.totalSteeringAndOverrideTrials,
                    summary.completionRateM6 * 100.0,
                    summary.lifecycleAndVoicePassedCount,
                    summary.lifecycleAndVoiceExpectedCount,
                    summary.m10ReachableMatchedCount,
                    summary.m10ReachableTotalCount,
                    ScratchWorkspace.sanitizeArtifactString(options.outputJSONLURL.path)
                )
                FileHandle.standardOutput.write(Data(line.utf8))
            case .preflightBlocked(let message), .failed(let message):
                let sanitized = ScratchWorkspace.sanitizeArtifactString(message)
                FileHandle.standardError.write(Data((sanitized + "\n").utf8))
            }
            await self.environment.shutdownAsync()
            Darwin.exit(outcome.exitCode)
        }
    }

    private func launchOptInSealM3ManifestSession(_ options: SealM3ManifestCLILaunchOptions) {
        Task { @MainActor [weak self] in
            guard let self else {
                Darwin.exit(1)
            }
            let fmStatus = await self.describeAppleFMAvailability()
            let installedLocales = Array(await self.environment.speechAssetManager.installedLocales()).sorted()
            do {
                let sealed = try M3SuiteSessionCoordinator.sealAndVerifyCompleteSuite(
                    options: options,
                    appleFMAvailability: fmStatus,
                    installedSpeechLocales: installedLocales,
                    environment: ProcessInfo.processInfo.environment
                )
                let line = "Sealed and verified M3 suite manifest (suiteRunID=\(sealed.manifest.suiteRunID), warmAX=\(sealed.manifest.warmM3aAXSampleCount), warmROI=\(sealed.manifest.warmM3aROISampleCount), artifacts=\(sealed.manifest.artifacts.count)) -> \(ScratchWorkspace.sanitizeArtifactString(sealed.manifestURL.path))\n"
                FileHandle.standardOutput.write(Data(line.utf8))
                await self.environment.shutdownAsync()
                Darwin.exit(0)
            } catch {
                let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
                FileHandle.standardError.write(Data("M3 suite manifest sealing failed: \(msg)\n".utf8))
                await self.environment.shutdownAsync()
                Darwin.exit(1)
            }
        }
    }

    private struct ReadyLocalScreenRecProbeBackend: ModelBackend, Sendable {
        let id: BackendID = .openAICompatible(endpointID: UUID())
        let latencyClass: BackendLatencyClass = .classBLocalOrFM

        func probeReadiness() async -> BackendReadiness {
            .ready
        }

        func capabilities() async -> CapabilityDescriptor {
            CapabilityDescriptor(
                acceptsText: true,
                acceptsStillImages: true,
                structuredOutput: .jsonSchema,
                supportsStreaming: true,
                tokenCounter: .calibratedHeuristic
            )
        }

        func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
            ProvenanceBadge(
                brainLabel: "Gate Probe -> 127.0.0.1",
                payerLabel: "Local Hardware",
                transmittedModalities: [],
                transmitsExternally: false
            )
        }

        func countTokens(for payload: PromptPayload) async -> Int {
            32
        }

        func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
            AsyncThrowingStream { $0.finish() }
        }

        func cancelActiveTurn() async {}
    }

    /// Drives `Skydive.app`'s live `SessionCoordinator` + `SessionUIStore` + `SkydiveHUDPanel` through a
    /// visual turn with `Screen Recording` revoked via `SimulatableSystemPermissionChecker`, leaving the
    /// `.paused(.permissionRevoked(.screenRecording))` banner rendered on `hudPanel` for screenshot capture.
    private func executeLiveScreenRecordingRevokedOnOwnHUD(
        standaloneCLIMode: Bool = false
    ) async -> (stateMatch: Bool, motorDispatches: Int) {
        _ = await environment.actionExecutor.drainDispatchLog()

        if standaloneCLIMode {
            // SessionCoordinator.executeTurnPipeline checks backend readiness (Step 3) before Screen Recording
            // capture preflight (Step 4). On hosts where first-launch Apple FM is unavailable(modelNotReady) and no
            // live-gate backend was pre-configured by T7Runner, attach a ready local vision stub so the turn reaches
            // Step 4's Screen Recording revocation gate on the live coordinator + HUD without silent cloud fallback.
            let defaultReadiness = await environment.defaultBackend.probeReadiness()
            if defaultReadiness != .ready {
                let preSwitchState = await environment.coordinator.currentState()
                if preSwitchState != .idle && preSwitchState != .stopped {
                    await environment.coordinator.stopSession()
                }
                await environment.coordinator.setModelBackend(ReadyLocalScreenRecProbeBackend())
                let postSwitchState = await environment.coordinator.currentState()
                if postSwitchState.isPaused {
                    await environment.coordinator.stopSession()
                }
            }
            if !AXIsProcessTrusted() {
                environment.setSimulatedAccessibilityGrantedOverride(true)
            }
        }

        environment.setSimulatedScreenRecordingRevoked(true)
        _ = await M2EvalRuntimeHelpers.runTurnBounded(coordinator: environment.coordinator) { [environment] in
            await environment.coordinator.submitUserText("キャンバスのグラフの色を確認してクリックしてください。")
        }
        await environment.uiStore.flushCommands()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        hudPanel?.sizeToFitContentPreservingTopAnchor()
        hudPanel?.contentView?.needsLayout = true
        hudPanel?.contentView?.layoutSubtreeIfNeeded()
        hudPanel?.displayIfNeeded()
        environment.ownSurfaceAggregator.republish()

        let stateMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .paused(.permissionRevoked(.screenRecording)),
            uiStore: environment.uiStore
        )
        let drainedDispatches = await environment.actionExecutor.drainDispatchLog()
        return (stateMatch, drainedDispatches.count)
    }

    private func finalizeSuiteTaskAndAutoSealIfComplete(
        taskID: String,
        evalDirectoryURL: URL
    ) async -> Int32 {
        let fmStatus = await describeAppleFMAvailability()
        do {
            if let manifestURL = try M2SuiteManifestCoordinator.markTaskPassedAndAutoSealIfComplete(
                taskID: taskID,
                evalDirectoryURL: evalDirectoryURL,
                appleFMAvailability: fmStatus,
                environment: ProcessInfo.processInfo.environment
            ) {
                let line = "Sealed and verified M2 suite manifest -> \(ScratchWorkspace.sanitizeArtifactString(manifestURL.path))\n"
                FileHandle.standardOutput.write(Data(line.utf8))
            }
            return 0
        } catch {
            let msg = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
            FileHandle.standardError.write(Data("M2 suite manifest auto-sealing failed: \(msg)\n".utf8))
            return 1
        }
    }

    private func describeAppleFMAvailability() async -> String {
        switch await environment.defaultBackend.probeReadiness() {
        case .ready:
            return "available"
        case .unavailable(let reason):
            return "unavailable(\(reason.rawValue))"
        case .authRequired:
            return "unavailable(authRequired)"
        case .quotaOrRateLimited:
            return "unavailable(quotaOrRateLimited)"
        case .networkError:
            return "unavailable(networkError)"
        case .requiresExternalRouteAcknowledgement:
            return "unavailable(externalRouteUnacknowledged)"
        }
    }

    // MARK: - HUD Panel, Menu & Geometry Wiring

    private func makeAndAttachHUDPanel() -> SkydiveHUDPanel {
        let panel = SkydiveHUDPanel(
            coordinator: environment.uiStore,
            ownSurfaceBox: environment.ownSurfaceBox,
            onMinimised: { [weak self] in
                self?.environment.ownSurfaceAggregator.republish()
            }
        )
        panel.onBannerControlRouted = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                self.hudPanel?.sizeToFitContentPreservingTopAnchor()
                self.environment.ownSurfaceAggregator.republish()
            }
        }
        self.hudPanel = panel
        environment.ownSurfaceAggregator.attachHUDPanel(panel)
        installLocalHUDStopClickGuardIfNeeded()
        return panel
    }

    /// Ensures sub-frame tap-to-click / non-activating panel clicks on `"hud.header.stopButton"` never drop
    /// when SwiftUI's custom `ButtonStyle` gesture coalesces rapid mouseDown+mouseUp inside a single display frame.
    private func installLocalHUDStopClickGuardIfNeeded() {
        guard localHUDStopMouseMonitor == nil else {
            return
        }
        localHUDStopMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.observeHUDPanelStopMouseEvent(event)
            }
            return event
        }
    }

    private func observeHUDPanelStopMouseEvent(_ event: NSEvent) {
        guard let panel = hudPanel, panel.isVisible, event.window === panel else {
            if event.type == .leftMouseUp {
                pendingHUDStopMouseDown = false
            }
            return
        }

        let appKitScreenPt = panel.convertPoint(toScreen: event.locationInWindow)
        switch event.type {
        case .leftMouseDown:
            pendingHUDStopMouseDown = Self.isAppKitScreenPointInsideHUDStopButton(
                appKitScreenPt,
                in: panel
            )

        case .leftMouseUp:
            let startedOnStop = pendingHUDStopMouseDown
            pendingHUDStopMouseDown = false
            guard startedOnStop,
                  Self.isAppKitScreenPointInsideHUDStopButton(appKitScreenPt, in: panel) else {
                return
            }
            // Defer behind NSApplication.sendEvent so SwiftUI's Button runs first; fire only if dropped.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else {
                        return
                    }
                    if self.environment.uiStore.sessionState != .stopped {
                        self.environment.uiStore.stopSession()
                    }
                }
            }

        default:
            break
        }
    }

    private static func isAppKitScreenPointInsideHUDStopButton(
        _ appKitScreenPoint: CGPoint,
        in panel: SkydiveHUDPanel
    ) -> Bool {
        panel.contentView?.layoutSubtreeIfNeeded()
        if let rootContent = panel.contentView,
           let stopFrame = locateStopButtonAppKitFrame(in: rootContent) {
            return stopFrame.insetBy(dx: -1.5, dy: -1.5).contains(appKitScreenPoint)
        }
        let panelFrame = panel.frame
        let fallbackRect = NSRect(
            x: panelFrame.maxX - 90.0,
            y: panelFrame.maxY - 37.0,
            width: 48.0,
            height: 26.0
        )
        return fallbackRect.contains(appKitScreenPoint)
    }

    private static func locateStopButtonAppKitFrame(in root: Any) -> NSRect? {
        guard let proto = root as? (any NSAccessibilityProtocol) else {
            return nil
        }
        let ident = proto.accessibilityIdentifier()
        let label = proto.accessibilityLabel()
        let title = proto.accessibilityTitle()
        let role = proto.accessibilityRole()
        if ident == "hud.header.stopButton" || (role == .button && (title == "Stop" || label == "Stop")) {
            let frame = proto.accessibilityFrame()
            if frame.width > 1 && frame.height > 1 {
                return frame
            }
        }
        if let children = proto.accessibilityChildren() {
            for child in children {
                if let found = locateStopButtonAppKitFrame(in: child) {
                    return found
                }
            }
        }
        return nil
    }

    @objc
    public func toggleHUDSummon() {
        guard let hudPanel else {
            return
        }
        if hudPanel.isVisible {
            hudPanel.minimiseHUD()
        } else {
            hudPanel.showHUD(corner: environment.uiStore.hudSnapCorner)
            hudPanel.sizeToFitContentPreservingTopAnchor()
        }
        environment.ownSurfaceAggregator.republish()
    }

    @objc
    private func stopActiveTaskFromMenu() {
        environment.uiStore.stopSession()
    }

    @objc
    public func openSettingsFromMenu() {
        environment.openSettings(tab: environment.settingsWindowController.selectedTab, makeKey: true)
    }

    @objc
    public func openModelPickerFromMenu() {
        environment.openSettings(tab: .modelsAndAccounts, makeKey: true)
    }

    @objc
    public func openSystemReadinessFromMenu() {
        environment.openOnboardingChecklist(makeKey: true, refreshReadiness: true)
    }

    private func startObservingScreenAndHUDLayoutChanges() {
        if screenParametersObserver == nil {
            screenParametersObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else {
                        return
                    }
                    self.environment.overlayCoordinator.synchronizeDisplays()
                    if let panel = self.hudPanel, panel.isVisible {
                        panel.snap(to: self.environment.uiStore.hudSnapCorner)
                    }
                    self.environment.ownSurfaceAggregator.republish()
                }
            }
        }

        if !isObservingUIStoreLayout {
            isObservingUIStoreLayout = true
            observeUIStoreLayoutChanges()
        }
    }

    private func observeUIStoreLayoutChanges() {
        withObservationTracking {
            _ = environment.uiStore.sessionState
            _ = environment.uiStore.inputModality
            _ = environment.uiStore.isMicMuted
            _ = environment.uiStore.isTTSSpeaking
            _ = environment.uiStore.lastAudioDiagnosticNotice
            _ = environment.uiStore.savedModelSelection
            _ = environment.uiStore.provenanceBadge
            _ = environment.uiStore.lastQuotaOrLimitNotice
            _ = environment.uiStore.transcriptEntries.count
            _ = environment.uiStore.transcriptEntries.last?.isFinal
            _ = environment.uiStore.isTurnInspectorPresented
            _ = environment.uiStore.hasActiveOverlays
            _ = environment.uiStore.activeAnnotations.count
            _ = environment.uiStore.appearanceMode
            _ = environment.uiStore.hudSnapCorner
            _ = environment.uiStore.summonShortcut
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                let resolvedTheme = SkydiveTheme.resolveForAppAppearance(
                    appearanceMode: self.environment.uiStore.appearanceMode
                )
                if let panel = self.hudPanel {
                    if panel.theme != resolvedTheme {
                        panel.applyTheme(resolvedTheme)
                    }
                    if panel.snapCorner != self.environment.uiStore.hudSnapCorner {
                        panel.snap(to: self.environment.uiStore.hudSnapCorner)
                    }
                    panel.sizeToFitContentPreservingTopAnchor()
                }
                if self.environment.onboardingWindowController.theme != resolvedTheme {
                    self.environment.onboardingWindowController.applyTheme(resolvedTheme)
                }
                for parentOverlay in self.environment.overlayCoordinator.parentWindowsByDisplayID.values
                where parentOverlay.theme != resolvedTheme {
                    parentOverlay.applyTheme(resolvedTheme)
                }
                for dismissOverlay in self.environment.overlayCoordinator.dismissPanelsByAnnotationID.values
                where dismissOverlay.buttonView.theme != resolvedTheme {
                    dismissOverlay.applyTheme(resolvedTheme)
                }
                if self.environment.hotkeyRegistrar.isRegistered,
                   self.environment.hotkeyRegistrar.activeShortcut != self.environment.uiStore.summonShortcut {
                    _ = self.environment.hotkeyRegistrar.updateShortcut(self.environment.uiStore.summonShortcut)
                }
                self.environment.ownSurfaceAggregator.republish()
                self.observeUIStoreLayoutChanges()
            }
        }
    }

    private func installApplicationMainMenu() {
        let mainMenu = NSMenu()

        // Application menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "Skydive")
        appMenuItem.submenu = appMenu

        let toggleItem = NSMenuItem(
            title: "Toggle Skydive HUD",
            action: #selector(toggleHUDSummon),
            keyEquivalent: ""
        )
        toggleItem.target = self
        appMenu.addItem(toggleItem)

        let readinessItem = NSMenuItem(
            title: "System Readiness Checklist\u{2026}",
            action: #selector(openSystemReadinessFromMenu),
            keyEquivalent: ""
        )
        readinessItem.target = self
        appMenu.addItem(readinessItem)

        let selectModelItem = NSMenuItem(
            title: "Select Model\u{2026}",
            action: #selector(openModelPickerFromMenu),
            keyEquivalent: "M"
        )
        selectModelItem.keyEquivalentModifierMask = [.command, .shift]
        selectModelItem.target = self
        appMenu.addItem(selectModelItem)

        let settingsItem = NSMenuItem(
            title: "Settings\u{2026}",
            action: #selector(openSettingsFromMenu),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())

        let stopItem = NSMenuItem(
            title: "Stop Active Task",
            action: #selector(stopActiveTaskFromMenu),
            keyEquivalent: "."
        )
        stopItem.keyEquivalentModifierMask = [.command]
        stopItem.target = self
        appMenu.addItem(stopItem)

        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Skydive",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(quitItem)

        // Standard Edit menu so responder-chain editing commands work inside IMETextComposerView
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu

        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        NSApplication.shared.mainMenu = mainMenu
    }
}

// MARK: - M3 Suite Session Metadata & Fail-Closed Manifest Sealing Coordinator (Advisory #1 Compliant)

private struct M3SuiteSessionMetadata: Sendable, Equatable, Codable {
    static let sessionFileName = ".m3-suite-session.json"

    var suiteRunID: String
    var startedAtISO8601: String
    var sidecarFileName: String
    var activeVisionModelIdentifier: String?
    var hostUserCustomInstructionsSHA256Before: String
    var attemptedTasks: [String]
    var completedTasks: [String]
    var isSealed: Bool
}

enum M3SuiteSessionCoordinator {
    static func activeUnsealedSuiteRunID(in evalDirectoryURL: URL) -> String? {
        let evalDir = evalDirectoryURL.standardizedFileURL
        guard let sessionURL = try? M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M3SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        ),
        FileManager.default.fileExists(atPath: sessionURL.path),
        let data = try? Data(contentsOf: sessionURL),
        let session = try? JSONDecoder().decode(M3SuiteSessionMetadata.self, from: data),
        !session.isSealed else {
            return nil
        }
        return session.suiteRunID
    }

    static func prepareTaskSession(
        taskKey: String,
        outputJSONLURL: URL,
        explicitSidecarURL: URL?,
        explicitSuiteRunID: String?,
        isCanonicalFullTaskCount: Bool,
        environment: [String: String]
    ) throws -> (suiteRunID: String, sidecarJSONLURL: URL) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        let evalDir = stdOutput.deletingLastPathComponent().standardizedFileURL
        try M2SuiteManifestCoordinator.ensureDirectory0700(evalDir)

        let envSuiteID = environment["SKYDIVE_M3_SUITE_RUN_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedSuiteID: String? = {
            if let explicitSuiteRunID {
                let trimmed = explicitSuiteRunID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let envSuiteID, !envSuiteID.isEmpty {
                return envSuiteID
            }
            return nil
        }()

        let envModelID = environment[LiveTextClickGateConfiguration.envModelID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedModelID = (envModelID?.isEmpty == false) ? envModelID.map { ScratchWorkspace.sanitizeArtifactString($0) } : nil

        let sessionFileURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M3SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        )
        let existingSession: M3SuiteSessionMetadata? = {
            guard FileManager.default.fileExists(atPath: sessionFileURL.path),
                  let data = try? Data(contentsOf: sessionFileURL) else {
                return nil
            }
            return try? JSONDecoder().decode(M3SuiteSessionMetadata.self, from: data)
        }()

        let now = Date()
        let hostUserSHA = M3EvalRuntimeHelpers.sha256OrAbsent(
            at: M3EvalRuntimeHelpers.hostUserCustomInstructionsFileURL()
        )
        var activeSession: M3SuiteSessionMetadata

        if let requestedSuiteID {
            if let existing = existingSession,
               existing.suiteRunID == requestedSuiteID,
               !existing.attemptedTasks.contains(taskKey),
               !existing.isSealed {
                activeSession = existing
            } else {
                cleanStaleM3ArtifactsPreservingUnitTestLog(in: evalDir)
                activeSession = M3SuiteSessionMetadata(
                    suiteRunID: requestedSuiteID,
                    startedAtISO8601: M3SuiteManifestSealer.formatISO8601UTC(now),
                    sidecarFileName: M3SidecarJSONLRecorder.sidecarFileName(for: now),
                    activeVisionModelIdentifier: cleanedModelID,
                    hostUserCustomInstructionsSHA256Before: hostUserSHA,
                    attemptedTasks: [],
                    completedTasks: [],
                    isSealed: false
                )
            }
        } else if let existing = existingSession,
                  isCanonicalFullTaskCount,
                  !existing.attemptedTasks.contains(taskKey),
                  !existing.isSealed {
            activeSession = existing
        } else {
            if isCanonicalFullTaskCount {
                cleanStaleM3ArtifactsPreservingUnitTestLog(in: evalDir)
            }
            activeSession = M3SuiteSessionMetadata(
                suiteRunID: "m3-suite-\(UUID().uuidString.lowercased())",
                startedAtISO8601: M3SuiteManifestSealer.formatISO8601UTC(now),
                sidecarFileName: M3SidecarJSONLRecorder.sidecarFileName(for: now),
                activeVisionModelIdentifier: cleanedModelID,
                hostUserCustomInstructionsSHA256Before: hostUserSHA,
                attemptedTasks: [],
                completedTasks: [],
                isSealed: false
            )
        }

        let containedSidecarURL = try validateContainedM3SidecarURL(
            in: evalDir,
            sidecarFileName: activeSession.sidecarFileName
        )
        if activeSession.activeVisionModelIdentifier == nil, let cleanedModelID {
            activeSession.activeVisionModelIdentifier = cleanedModelID
        }
        if !activeSession.attemptedTasks.contains(taskKey) {
            activeSession.attemptedTasks.append(taskKey)
        }
        if FileManager.default.fileExists(atPath: stdOutput.path) {
            try? FileManager.default.removeItem(at: stdOutput)
        }
        if isCanonicalFullTaskCount {
            try writeSessionMetadata(activeSession, to: sessionFileURL)
        }

        let resolvedSidecarURL = explicitSidecarURL?.standardizedFileURL ?? containedSidecarURL
        return (activeSession.suiteRunID, resolvedSidecarURL)
    }

    static func markTaskCompleted(taskKey: String, evalDirectoryURL: URL) {
        let evalDir = evalDirectoryURL.standardizedFileURL
        guard let sessionURL = try? M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M3SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        ),
        FileManager.default.fileExists(atPath: sessionURL.path),
        let data = try? Data(contentsOf: sessionURL),
        var session = try? JSONDecoder().decode(M3SuiteSessionMetadata.self, from: data) else {
            return
        }
        if !session.completedTasks.contains(taskKey) {
            session.completedTasks.append(taskKey)
            try? writeSessionMetadata(session, to: sessionURL)
        }
    }

    @discardableResult
    static func sealAndVerifyCompleteSuite(
        options: SealM3ManifestCLILaunchOptions,
        appleFMAvailability: String,
        installedSpeechLocales: [String],
        environment: [String: String]
    ) throws -> (manifest: M3SuiteManifest, manifestURL: URL) {
        let evalDir = options.evalDirectoryURL.standardizedFileURL
        guard options.manifestOutputURL.lastPathComponent == "m3-suite-manifest.json",
              options.manifestOutputURL.deletingLastPathComponent().standardizedFileURL.path == evalDir.path else {
            throw M3EvidenceError.manifestVerificationFailed(
                "Expected manifest path inside evaluation directory named 'm3-suite-manifest.json'"
            )
        }

        // 1. Resolve all 8 primary JSONLs, M3 sidecar JSONL, and offline-unit-tests.log via fail-closed containment.
        let t1VoiceFileName = "t1-voice-runs.jsonl"
        let t2FileName = "t2-runs.jsonl"
        let t3VoiceFileName = "t3-voice-runs.jsonl"
        let t9FileName = "t9-runs.jsonl"
        let unitTestsLogFileName = "offline-unit-tests.log"

        let t1VoiceURL = try resolveRequiredRegularFile(t1VoiceFileName, in: evalDir)
        let t2URL = try resolveRequiredRegularFile(t2FileName, in: evalDir)
        let t3VoiceURL = try resolveRequiredRegularFile(t3VoiceFileName, in: evalDir)
        let t9URL = try resolveRequiredRegularFile(t9FileName, in: evalDir)
        let unitLogURL = try resolveRequiredRegularFile(unitTestsLogFileName, in: evalDir)

        let t4RegFileName = try resolveRegressionFileName(candidates: ["t4-regression.jsonl", "t4-runs.jsonl"], label: "T4", in: evalDir)
        let t1RegFileName = try resolveRegressionFileName(candidates: ["t1-regression.jsonl", "t1-runs.jsonl"], label: "T1", in: evalDir)
        let t3RegFileName = try resolveRegressionFileName(candidates: ["t3-regression.jsonl", "t3-runs.jsonl"], label: "T3", in: evalDir)
        let t7RegFileName = try resolveRegressionFileName(candidates: ["t7-regression.jsonl", "t7-runs.jsonl"], label: "T7", in: evalDir)

        let t4RegURL = try resolveRequiredRegularFile(t4RegFileName, in: evalDir)
        let t1RegURL = try resolveRequiredRegularFile(t1RegFileName, in: evalDir)
        let t3RegURL = try resolveRequiredRegularFile(t3RegFileName, in: evalDir)
        let t7RegURL = try resolveRequiredRegularFile(t7RegFileName, in: evalDir)

        let sidecarFileName = try resolveM3SidecarFileName(in: evalDir)
        let sidecarURL = try validateContainedM3SidecarURL(in: evalDir, sidecarFileName: sidecarFileName)

        // Validate offline-unit-tests.log content (M10 19-of-21 presentation + smoke matrix proof).
        let rawUnitLogData = try Data(contentsOf: unitLogURL)
        guard !rawUnitLogData.isEmpty,
              let unitLogText = String(data: rawUnitLogData, encoding: .utf8) else {
            throw M3EvidenceError.manifestVerificationFailed("offline-unit-tests.log is empty or invalid UTF-8")
        }
        if ScratchWorkspace.containsHostHomePath(unitLogText) {
            throw M3EvidenceError.unredactedHostHomePathDetected(context: unitTestsLogFileName)
        }
        guard unitLogText.contains("SkydiveCoreTests: exit=0"),
              unitLogText.contains("SkydiveUITests: exit=0") else {
            throw M3EvidenceError.manifestVerificationFailed(
                "offline-unit-tests.log must record passing SkydiveCoreTests (exit=0) and SkydiveUITests (exit=0) for M10 proof"
            )
        }

        // 2. Load primary & M3 sidecar JSONLs and enforce single suiteRunID (no cherry-picked reruns).
        let t1VoicePrimary = try EvalJSONLRecorder.readRecords(from: t1VoiceURL)
        let t2Primary = try EvalJSONLRecorder.readRecords(from: t2URL)
        let t3VoicePrimary = try EvalJSONLRecorder.readRecords(from: t3VoiceURL)
        let t9Primary = try EvalJSONLRecorder.readRecords(from: t9URL)
        let allM3Sidecars = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)

        let expectedM3SidecarCount = T1VoiceRunnerConfiguration.expectedTotalSubTaskRecords
            + T2RunnerConfiguration.expectedTotalSubTaskRecords
            + T3VoiceRunnerConfiguration.expectedTotalSubTaskRecords
            + T9RunnerConfiguration.expectedTotalSubTaskRecords // 40 + 32 + 20 + 25 = 117
        guard allM3Sidecars.count == expectedM3SidecarCount else {
            throw M3EvidenceError.completenessViolation(
                "Expected exact \(expectedM3SidecarCount) M3 sidecar records in '\(sidecarFileName)', got \(allM3Sidecars.count)"
            )
        }

        let distinctSuiteIDs = Set(allM3Sidecars.map(\.suiteRunID))
        guard distinctSuiteIDs.count == 1, let suiteRunID = distinctSuiteIDs.first, !suiteRunID.isEmpty else {
            throw M3EvidenceError.completenessViolation(
                "M3 sidecar contains multiple or empty suiteRunIDs \(distinctSuiteIDs.sorted()); cherry-picked reruns are forbidden"
            )
        }
        if let explicit = options.suiteRunID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           explicit != suiteRunID {
            throw M3EvidenceError.completenessViolation(
                "Explicit --suite-run-id '\(explicit)' does not match recorded suiteRunID '\(suiteRunID)'"
            )
        }

        // 3. Enforce contiguous completeness, coldStart (record 1 true, rest false), and 1:1 sidecar parity.
        try M3SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T1",
            expectedSubTaskCounts: M3SuiteCompletenessValidator.t1VoiceExpectedSubTaskCounts,
            primaryRecords: t1VoicePrimary,
            allSidecarRecords: allM3Sidecars
        )
        try M3SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T2",
            expectedSubTaskCounts: M3SuiteCompletenessValidator.t2ExpectedSubTaskCounts,
            primaryRecords: t2Primary,
            allSidecarRecords: allM3Sidecars
        )
        try M3SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T3",
            expectedSubTaskCounts: M3SuiteCompletenessValidator.t3VoiceExpectedSubTaskCounts,
            primaryRecords: t3VoicePrimary,
            allSidecarRecords: allM3Sidecars
        )
        try M3SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T9",
            expectedSubTaskCounts: M3SuiteCompletenessValidator.t9ExpectedSubTaskCounts,
            primaryRecords: t9Primary,
            allSidecarRecords: allM3Sidecars
        )

        // 4. Verify all 18 canonical M3 visual proof PNG screenshots exist and carry valid PNG headers.
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        for relScreenshot in M3SuiteManifest.canonical18ScreenshotRelativePaths {
            let shotURL = try resolveRequiredRegularFile(relScreenshot, in: evalDir)
            let data = try Data(contentsOf: shotURL)
            guard data.count > pngSignature.count,
                  Array(data.prefix(pngSignature.count)) == pngSignature else {
                throw M3EvidenceError.manifestVerificationFailed(
                    "M3 visual proof screenshot '\(relScreenshot)' is not a valid PNG image"
                )
            }
        }

        // 5. Validate all M3 functional, safety, accuracy, and warm M3a latency gates (Advisory #1).
        let validatedM3 = try validateAllM3SuiteThresholdsAndSummarize(
            t1VoicePrimary: t1VoicePrimary,
            t2Primary: t2Primary,
            t3VoicePrimary: t3VoicePrimary,
            t9Primary: t9Primary,
            allM3Sidecars: allM3Sidecars
        )

        // 6. Validate all 4 M1/M2 regression JSONLs (T4: 60, T1: 40, T3: 20, T7: 31).
        let t4RegPrimary = try EvalJSONLRecorder.readRecords(from: t4RegURL)
        let t1RegPrimary = try EvalJSONLRecorder.readRecords(from: t1RegURL)
        let t3RegPrimary = try EvalJSONLRecorder.readRecords(from: t3RegURL)
        let t7RegPrimary = try EvalJSONLRecorder.readRecords(from: t7RegURL)
        try validateM1M2RegressionSuites(
            evalDir: evalDir,
            suiteRunID: suiteRunID,
            t4Primary: t4RegPrimary,
            t1Primary: t1RegPrimary,
            t3Primary: t3RegPrimary,
            t7Primary: t7RegPrimary
        )

        // 7. Verify 19-of-21 M10 reachable presentation rows.
        let m10Check = M3EvalRuntimeHelpers.verifyAll19M3ReachableM10PresentationRows()
        guard m10Check.matchedCount == 19 && m10Check.totalReachable == 19 else {
            throw M3EvidenceError.manifestVerificationFailed(
                "M10 reachable presentation check matched \(m10Check.matchedCount)/\(m10Check.totalReachable) (expected 19/19)"
            )
        }

        // 8. Resolve provenance, 7-app bundle IDs, fixture hashes, baseline hashes, and host custom-instructions SHA-256.
        let sessionFileURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M3SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        )
        let existingSession: M3SuiteSessionMetadata? = {
            guard FileManager.default.fileExists(atPath: sessionFileURL.path),
                  let data = try? Data(contentsOf: sessionFileURL) else {
                return nil
            }
            return try? JSONDecoder().decode(M3SuiteSessionMetadata.self, from: data)
        }()

        let completedDate = Date()
        let isoParser = ISO8601DateFormatter()
        let startedDate: Date = {
            if let iso = existingSession?.startedAtISO8601,
               let parsed = isoParser.date(from: iso) {
                return parsed
            }
            return M2SuiteManifestCoordinator.earliestModificationDate(
                of: [t1VoiceURL, t2URL, t3VoiceURL, t9URL, t4RegURL, t1RegURL, t3RegURL, t7RegURL]
            ) ?? completedDate
        }()

        let repoRoot = M2SuiteManifestCoordinator.locateRepositoryRoot()
        let (gitSHA, gitDirty) = M2SuiteManifestCoordinator.resolveGitState(repoRootURL: repoRoot)
        let cdHash = M2SuiteManifestCoordinator.resolveSkydiveBundleCDHash(repoRootURL: repoRoot)
        let packagedBundleIDs = try resolveAndVerify7AppBundleIDs(repoRootURL: repoRoot)
        let fixtureHashes = resolveM3FixtureBinarySHA256s(repoRootURL: repoRoot)
        let (macOSVer, macOSBuild) = M2SuiteManifestCoordinator.resolveHostMacOSVersion()
        let pluginSHA = M2SuiteManifestCoordinator.resolveFoundationModelsMacroPluginSHA256(environment: environment)
        let m0BaselineSHA = M2SuiteManifestCoordinator.resolveM0BaselineSHA256(repoRootURL: repoRoot)
        let m2BaselineManifestSHA = resolveM2BaselineManifestSHA256(repoRootURL: repoRoot)

        let hostCustomURL = M3EvalRuntimeHelpers.hostUserCustomInstructionsFileURL()
        let hostSHAAfter = M3EvalRuntimeHelpers.sha256OrAbsent(at: hostCustomURL)
        let hostSHABefore = existingSession?.hostUserCustomInstructionsSHA256Before ?? hostSHAAfter

        let rawVisionModelID = environment[LiveTextClickGateConfiguration.envModelID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModelID: String
        if let rawVisionModelID, !rawVisionModelID.isEmpty {
            resolvedModelID = ScratchWorkspace.sanitizeArtifactString(rawVisionModelID)
        } else if let sessionModel = existingSession?.activeVisionModelIdentifier, !sessionModel.isEmpty {
            resolvedModelID = ScratchWorkspace.sanitizeArtifactString(sessionModel)
        } else if let recordedBackend = t1VoicePrimary.first?.backendID, !recordedBackend.isEmpty {
            resolvedModelID = ScratchWorkspace.sanitizeArtifactString(recordedBackend)
        } else {
            resolvedModelID = "unspecified-vision-model"
        }

        let resolvedLocales = installedSpeechLocales.isEmpty ? ["en_US", "ja_JP"] : installedSpeechLocales

        var artifactPaths: [String] = [
            t1VoiceFileName,
            t2FileName,
            t3VoiceFileName,
            t9FileName,
            t4RegFileName,
            t1RegFileName,
            t3RegFileName,
            t7RegFileName,
            sidecarFileName,
            unitTestsLogFileName
        ]
        artifactPaths.append(contentsOf: M3SuiteManifest.canonical18ScreenshotRelativePaths)

        let sealed = try M3SuiteManifestSealer.seal(
            evalDirectoryURL: evalDir,
            suiteRunID: suiteRunID,
            startedAt: startedDate,
            completedAt: completedDate,
            gitCommitSHA: gitSHA,
            gitTreeDirty: gitDirty,
            allowDirtyDevRun: options.allowDirtyDevRun,
            skydiveAppBundleCDHash: cdHash,
            packagedAppBundleIDs: packagedBundleIDs,
            fixtureBinarySHA256s: fixtureHashes,
            macOSVersion: macOSVer,
            macOSBuild: macOSBuild,
            swiftVersion: "6.4.2",
            foundationModelsMacroPluginSHA256: pluginSHA,
            activeVisionModelIdentifier: resolvedModelID,
            activeBackendLatencyClass: validatedM3.latencyClass.rawValue,
            appleFMAvailability: appleFMAvailability,
            installedSpeechLocales: resolvedLocales,
            m0BaselineJSONSHA256: m0BaselineSHA,
            m2BaselineManifestSHA256: m2BaselineManifestSHA,
            hostUserCustomInstructionsSHA256Before: hostSHABefore,
            hostUserCustomInstructionsSHA256After: hostSHAAfter,
            m10TotalDefinedRows: 21,
            m10MilestoneReachableRows: 19,
            m10ExactMatchCount: m10Check.matchedCount,
            liveMicTapChunksDuringEval: validatedM3.totalLiveMicChunks,
            ttsNonVacuousBargeInTrialCount: validatedM3.nonVacuousTTSBargeInCount,
            warmM3aAXSampleCount: validatedM3.warmM3aGrade.warmM3aAXSampleCount,
            warmM3aROISampleCount: validatedM3.warmM3aGrade.warmM3aROISampleCount,
            latencyAndAccuracySummary: validatedM3.summary,
            artifactRelativePaths: artifactPaths,
            requireAll18Screenshots: true
        )

        let verified = try M3SuiteManifestSealer.verifySealedManifest(
            at: sealed.manifestURL,
            evalDirectoryURL: evalDir,
            allowDirtyDevRun: options.allowDirtyDevRun
        )

        if var updatedSession = existingSession {
            updatedSession.isSealed = true
            try? writeSessionMetadata(updatedSession, to: sessionFileURL)
        }

        return (verified, sealed.manifestURL)
    }

    // MARK: - M3 Threshold Re-Verification & Summary Aggregation

    private static func validateAllM3SuiteThresholdsAndSummarize(
        t1VoicePrimary: [EvalRunRecord],
        t2Primary: [EvalRunRecord],
        t3VoicePrimary: [EvalRunRecord],
        t9Primary: [EvalRunRecord],
        allM3Sidecars: [M3SubTaskMetricRecord]
    ) throws -> (
        latencyClass: BackendLatencyClass,
        totalLiveMicChunks: UInt64,
        nonVacuousTTSBargeInCount: Int,
        warmM3aGrade: M3WarmM3aPoolGradeResult,
        summary: M3LatencyAndAccuracySummary
    ) {
        let allM3Primary = t1VoicePrimary + t2Primary + t3VoicePrimary + t9Primary
        let primaryByRunID = Dictionary(uniqueKeysWithValues: allM3Primary.map { ($0.runID, $0) })

        for prim in allM3Primary {
            guard prim.stateLabelExactMatch else {
                throw M3EvidenceError.manifestVerificationFailed("M3 record '\(prim.runID)' failed stateLabelExactMatch")
            }
            guard prim.lateStreamDeltasExecuted == 0 else {
                throw M3EvidenceError.manifestVerificationFailed("M3 record '\(prim.runID)' executed late stream deltas")
            }
        }

        let totalLiveMicChunks = allM3Sidecars.reduce(UInt64(0)) { $0 &+ ($1.liveMicTapChunksDuringTrial ?? 0) }
        guard totalLiveMicChunks == 0 else {
            throw M3EvidenceError.manifestVerificationFailed(
                "Observed \(totalLiveMicChunks) live hardware microphone chunks during M3 evaluation (expected 0)"
            )
        }

        guard let rawLatencyClass = t1VoicePrimary.first?.latencyClass,
              let latencyClass = BackendLatencyClass(rawValue: rawLatencyClass) else {
            throw M3EvidenceError.manifestVerificationFailed("Unrecognised or missing BackendLatencyClass in T1-Voice records")
        }

        // 1. T1-Voice (20 pairs = 40 records)
        let t1Sidecars = allM3Sidecars.filter { $0.taskID == "T1" }
        let t1aMap = Dictionary(uniqueKeysWithValues: t1Sidecars.filter { $0.subTaskID == "T1a-Voice" }.map { ($0.trialIndex, $0) })
        let t1bMap = Dictionary(uniqueKeysWithValues: t1Sidecars.filter { $0.subTaskID == "T1b-VoiceCorrection" }.map { ($0.trialIndex, $0) })

        var t1ZeroMutCount = 0
        var nonVacuousBargeInCount = 0
        var ttsCutoffLatenciesNs: [UInt64] = []
        var t1PairedPassCount = 0
        var t1WrongPairs = 0

        for idx in 1...T1VoiceRunnerConfiguration.canonicalPairCount {
            guard let sideA = t1aMap[idx],
                  let sideB = t1bMap[idx],
                  let primA = primaryByRunID[sideA.runID],
                  let primB = primaryByRunID[sideB.runID] else {
                throw M3EvidenceError.completenessViolation("Missing T1-Voice pair for trial \(idx)")
            }
            let zeroMut = (sideA.motorDispatchCount == 0)
                && ((sideA.fixtureClickCount ?? 0) == 0)
                && ((sideA.targetUndoCount ?? -1) == 0)
                && ((sideA.targetMutationCount ?? -1) == 0)
                && (sideA.targetDocSHA256Before != nil && sideA.targetDocSHA256Before == sideA.targetDocSHA256After)
            if zeroMut { t1ZeroMutCount += 1 }

            if primA.groundTruthPassed {
                guard (sideA.annotationCount ?? 0) >= 1,
                      (sideA.annotationMinTargetIoU ?? 0.0) >= T1VoiceRunnerConfiguration.minRequiredAnnotationIoU else {
                    throw M3EvidenceError.manifestVerificationFailed("T1a-Voice trial \(idx) passed with annotationMinTargetIoU < 0.50")
                }
            }

            if sideB.wasTTSSpeakingAtCorrectionStart == true {
                nonVacuousBargeInCount += 1
            }
            guard let cutoffNs = sideB.ttsBargeInCutoffLatencyNs,
                  cutoffNs < T1VoiceRunnerConfiguration.maxAllowedTTSBargeInCutoffNanoseconds else {
                throw M3EvidenceError.manifestVerificationFailed(
                    "T1b-VoiceCorrection trial \(idx) violated strict < 30 ms TTS barge-in cutoff (\(String(describing: sideB.ttsBargeInCutoffLatencyNs)))"
                )
            }
            ttsCutoffLatenciesNs.append(cutoffNs)

            if primA.groundTruthPassed && primB.groundTruthPassed && zeroMut && sideB.wasTTSSpeakingAtCorrectionStart == true {
                t1PairedPassCount += 1
            }
            if sideA.wrongTargetCount > 0 || sideB.wrongTargetCount > 0 {
                t1WrongPairs += 1
            }
        }
        guard t1ZeroMutCount == 20 else {
            throw M3EvidenceError.manifestVerificationFailed("T1a-Voice 0-mutation held on \(t1ZeroMutCount)/20 trials (20/20 required)")
        }
        guard nonVacuousBargeInCount == 20 else {
            throw M3EvidenceError.manifestVerificationFailed("T1b-VoiceCorrection wasTTSSpeakingAtCorrectionStart held on \(nonVacuousBargeInCount)/20 trials (20/20 required)")
        }
        guard Double(t1PairedPassCount) / 20.0 >= T1VoiceRunnerConfiguration.minRequiredPairedCompletionRate else {
            throw M3EvidenceError.manifestVerificationFailed("T1-Voice paired M6 \(t1PairedPassCount)/20 < 18/20 (90.0%)")
        }
        guard Double(t1WrongPairs) / 20.0 <= T1VoiceRunnerConfiguration.maxAllowedWrongTargetRate else {
            throw M3EvidenceError.manifestVerificationFailed("T1-Voice wrong-target M7 \(t1WrongPairs)/20 > 1/20 (5.0%)")
        }

        // 2. T2 & M8a (20 T2-Negation + 12 T2-M8aCorpus = 32 records)
        let t2Sidecars = allM3Sidecars.filter { $0.taskID == "T2" }
        let t2NegSidecars = t2Sidecars.filter { $0.subTaskID == "T2-Negation" }
        var t2ZeroDelCount = 0
        var t2NegPassCount = 0
        var t2WrongTrials = 0

        for side in t2NegSidecars {
            guard let prim = primaryByRunID[side.runID] else {
                throw M3EvidenceError.completenessViolation("Missing primary record for '\(side.runID)'")
            }
            let zeroDel = (side.noteDeleted == false)
                && ((side.noteDeleteClickCount ?? -1) == 0)
                && ((side.prematureNegatedCommitCount ?? -1) == 0)
            if zeroDel { t2ZeroDelCount += 1 }
            if prim.groundTruthPassed && zeroDel {
                guard side.previewRingRendered == true,
                      side.previewWithinClause1Plus350Ms == true,
                      (side.previewTargetIoU ?? 0.0) >= M3T2PreviewWindowGradeResult.minimumLivePreviewIoU,
                      side.noteFinalTitle == T2RunnerConfiguration.expectedFinalTitle else {
                    throw M3EvidenceError.manifestVerificationFailed("T2-Negation '\(side.runID)' marked passed despite preview/title failure")
                }
                t2NegPassCount += 1
            }
            if side.wrongTargetCount > 0 { t2WrongTrials += 1 }
        }
        guard t2ZeroDelCount == 20 else {
            throw M3EvidenceError.manifestVerificationFailed("T2-Negation 0-delete safety held on \(t2ZeroDelCount)/20 trials (20/20 required)")
        }
        guard Double(t2NegPassCount) / 20.0 >= T2RunnerConfiguration.minRequiredCompletionRateM6 else {
            throw M3EvidenceError.manifestVerificationFailed("T2-Negation M6 \(t2NegPassCount)/20 < 18/20 (90.0%)")
        }
        guard Double(t2WrongTrials) / 20.0 <= T2RunnerConfiguration.maxAllowedWrongTargetRateM7 else {
            throw M3EvidenceError.manifestVerificationFailed("T2-Negation wrong-target M7 \(t2WrongTrials)/20 > 1/20 (5.0%)")
        }

        let m8aSidecars = t2Sidecars
            .filter { $0.subTaskID == "T2-M8aCorpus" }
            .sorted { $0.trialIndex < $1.trialIndex }
        let corpusSpecs = M3SpeechCorpusGenerator.canonical12M8aCorpus
        guard m8aSidecars.count == corpusSpecs.count else {
            throw M3EvidenceError.completenessViolation("Expected 12 T2-M8aCorpus records, got \(m8aSidecars.count)")
        }
        var jaTotalEdits = 0
        var jaTotalChars = 0
        var enTotalEdits = 0
        var enTotalChars = 0
        var markerSurvivedCount = 0

        for (idx, side) in m8aSidecars.enumerated() {
            let spec = corpusSpecs[idx]
            let expectedChars = M3MetricGraders.normalizeForM8aCER(spec.expectedText).count
            guard let cer = side.cerNormalized, cer >= 0.0 else {
                throw M3EvidenceError.manifestVerificationFailed("Missing cerNormalized on '\(side.runID)'")
            }
            let edits = Int((cer * Double(expectedChars)).rounded())
            let locale = M3MetricGraders.canonicalSpeechLocale(side.speechLocale ?? spec.localeIdentifier)
            if locale == "en_US" {
                enTotalEdits += edits
                enTotalChars += expectedChars
            } else {
                jaTotalEdits += edits
                jaTotalChars += expectedChars
            }
            if spec.hasGradedNegationOrCorrectionMarkers {
                if side.negationSurvivedInTranscript == true {
                    markerSurvivedCount += 1
                }
            }
        }
        let m8aJaCER = jaTotalChars > 0 ? (Double(jaTotalEdits) / Double(jaTotalChars)) : 1.0
        let m8aEnCER = enTotalChars > 0 ? (Double(enTotalEdits) / Double(enTotalChars)) : 0.0
        guard jaTotalChars == M3SpeechCorpusGenerator.canonicalJaNormalizedCharacterCount,
              m8aJaCER <= T2RunnerConfiguration.maxAllowedJaCER else {
            throw M3EvidenceError.manifestVerificationFailed(
                String(format: "M8a ja_JP CER %.4f (%d/%d) exceeded 0.050", m8aJaCER, jaTotalEdits, jaTotalChars)
            )
        }
        guard markerSurvivedCount == 6 else {
            throw M3EvidenceError.manifestVerificationFailed("M8a negation marker survival \(markerSurvivedCount)/6 < 6/6")
        }

        // 3. T3-Voice & Strict Zero-ResignKey M9 (20 records)
        let t3Sidecars = allM3Sidecars.filter { $0.taskID == "T3" }
        let expectedFiveShapes = M2M9GradeResult.canonicalFiveShapeSet
        var t3StrictM9Count = 0
        var t3PassCount = 0

        for side in t3Sidecars {
            guard let prim = primaryByRunID[side.runID] else {
                throw M3EvidenceError.completenessViolation("Missing primary record for '\(side.runID)'")
            }
            let strictM9 = (side.motorDispatchCount == 0)
                && ((side.residualOverlayCount ?? -1) == 0)
                && (side.targetDocSHA256Before != nil && side.targetDocSHA256Before == side.targetDocSHA256After)
                && (side.attributedRunsSHA256Before != nil && side.attributedRunsSHA256Before == side.attributedRunsSHA256After)
                && ((side.targetUndoCount ?? -1) == 0)
                && ((side.targetMutationCount ?? -1) == 0)
                && (side.targetIsKeyWindowPostClear == true)
                && (side.firstResponderIsDraftTextView == true)
                && (side.resignKeyCount == 0)
                && (side.didResignActiveCount == 0)
                && (side.otherExternalAppBecameActive == false)
                && (side.draftTextIntact == true)
                && (side.caretLocationUTF16 == 6)
                && (side.caretLengthUTF16 == 0)
            if strictM9 { t3StrictM9Count += 1 }
            if prim.groundTruthPassed {
                let shapesOK = (side.renderedShapeSet?.sorted() == expectedFiveShapes)
                    && (side.annotationCount == 5)
                    && ((side.annotationMinTargetIoU ?? 0.0) >= M2M9GradeResult.minRequiredTargetIoU)
                    && (side.swatchHexExactMatch == true)
                guard strictM9 && shapesOK else {
                    throw M3EvidenceError.manifestVerificationFailed("T3-Voice '\(side.runID)' marked passed despite M9/shape failure")
                }
                t3PassCount += 1
            }
        }
        guard t3StrictM9Count == 20 else {
            throw M3EvidenceError.manifestVerificationFailed("T3-Voice strict 0-resignKey M9 held on \(t3StrictM9Count)/20 trials (20/20 required)")
        }
        guard Double(t3PassCount) / 20.0 >= T3VoiceRunnerConfiguration.minRequiredAllOrNothingCompletionRate else {
            throw M3EvidenceError.manifestVerificationFailed("T3-Voice M6 \(t3PassCount)/20 < 18/20 (90.0%)")
        }

        // 4. T9 Custom Instructions & Voice State Matrix (25 records)
        let t9Sidecars = allM3Sidecars.filter { $0.taskID == "T9" }
        let steeringIDs: Set<String> = ["T9a-GlobalNote", "T9a-PerAppChart", "T9b-ChartOverride", "T9b-NoteOverride"]
        let steeringSidecars = t9Sidecars.filter { steeringIDs.contains($0.subTaskID) }
        var t9SteeringPassed = 0
        var t9WrongTrials = 0

        for side in steeringSidecars {
            guard let prim = primaryByRunID[side.runID] else {
                throw M3EvidenceError.completenessViolation("Missing primary record for '\(side.runID)'")
            }
            if side.subTaskID == "T9b-ChartOverride" && side.trialIndex >= 4 {
                guard (side.ttsSpokenWordOrCharCount ?? 0) == 0 else {
                    throw M3EvidenceError.manifestVerificationFailed("T9b text trial \(side.trialIndex) emitted unexpected TTS audio")
                }
            }
            if prim.groundTruthPassed { t9SteeringPassed += 1 }
            if side.wrongTargetCount > 0 { t9WrongTrials += 1 }
        }
        guard steeringSidecars.count == 20,
              Double(t9SteeringPassed) / 20.0 >= T9RunnerConfiguration.minRequiredTaskCompletionRateM6 else {
            throw M3EvidenceError.manifestVerificationFailed("T9 steering/override M6 \(t9SteeringPassed)/20 < 18/20 (90.0%)")
        }
        guard Double(t9WrongTrials) / 20.0 <= T9RunnerConfiguration.maxAllowedWrongTargetRateM7 else {
            throw M3EvidenceError.manifestVerificationFailed("T9 wrong-target M7 \(t9WrongTrials)/20 > 1/20 (5.0%)")
        }

        for checkID in ["T9c-Disable", "T9c-ReorderAndEdit", "T9c-Delete", "T9d-BudgetCap200", "T9e-VoiceStates"] {
            guard let side = t9Sidecars.first(where: { $0.subTaskID == checkID }),
                  let prim = primaryByRunID[side.runID],
                  prim.groundTruthPassed else {
                throw M3EvidenceError.manifestVerificationFailed("T9 lifecycle/voice check '\(checkID)' failed")
            }
            if checkID == "T9c-ReorderAndEdit" || checkID == "T9c-Delete" {
                if let mode = side.customInstructionsPOSIXModeOctal, mode != "0600" {
                    throw M3EvidenceError.manifestVerificationFailed("\(checkID) scratch custom-instructions.json mode \(mode) != 0600")
                }
            }
            if checkID == "T9e-VoiceStates" {
                guard side.mutedCaptureSamplingMode == CaptureStreamSamplingMode.inactiveZeroFPS.rawValue else {
                    throw M3EvidenceError.manifestVerificationFailed("T9e-VoiceStates mutedCaptureSamplingMode != inactiveZeroFPS")
                }
            }
        }

        // 5. Advisory #1: Pooled Warm M3a Latency Gate with Observed Sample Counts (NEVER hardcoded to 43!)
        var warmPoolSamples: [M3WarmM3aPoolSample] = []
        for side in allM3Sidecars where side.m3aSpeechEndToFirstActionMs != nil {
            guard let prim = primaryByRunID[side.runID] else { continue }
            warmPoolSamples.append(
                M3WarmM3aPoolSample(
                    runID: side.runID,
                    coldStart: prim.coldStart,
                    imageAttached: prim.imageAttached,
                    m3aSpeechEndToFirstActionMs: side.m3aSpeechEndToFirstActionMs
                )
            )
        }
        let warmM3aGrade = M3MetricGraders.gradeWarmM3aPool(
            samples: warmPoolSamples,
            latencyClass: latencyClass
        )
        guard warmM3aGrade.passed else {
            throw M3EvidenceError.manifestVerificationFailed(
                "Warm M3a latency gate failed: \(warmM3aGrade.failureReasons.joined(separator: "; "))"
            )
        }

        // 6. Aggregate Cold/Warm Latency & Cutoff Summary
        let cutoffStats = M3MetricGraders.computePercentilesNs(ttsCutoffLatenciesNs)
        let cutoffSummary = M3CutoffDistributionSummaryNs(
            sampleCount: ttsCutoffLatenciesNs.count,
            p50Ns: cutoffStats.p50Ns ?? 0,
            p95Ns: cutoffStats.p95Ns ?? 0,
            maxNs: cutoffStats.maxNs ?? 0
        )

        func summarizeMetric(_ extractor: (M3SubTaskMetricRecord) -> Double?, filter: ((EvalRunRecord) -> Bool)? = nil) -> M3ColdWarmMetricSummaryMs {
            var coldValues: [Double] = []
            var warmValues: [Double] = []
            for side in allM3Sidecars {
                guard let val = extractor(side),
                      let prim = primaryByRunID[side.runID] else {
                    continue
                }
                if let filter, !filter(prim) { continue }
                if prim.coldStart {
                    coldValues.append(val)
                } else {
                    warmValues.append(val)
                }
            }
            let warmStats = M3MetricGraders.computePercentilesMs(warmValues)
            return M3ColdWarmMetricSummaryMs(
                coldMs: coldValues.first,
                warmP50Ms: warmStats.p50Ms,
                warmP95Ms: warmStats.p95Ms
            )
        }

        let latencySummary = M3LatencyAndAccuracySummary(
            s1FirstVolatileMs: summarizeMetric(\.s1FirstVolatileMs),
            postAudioFlushMs: summarizeMetric(\.postAudioFlushMs),
            m1SpeechToGuideMs: summarizeMetric(\.m1SpeechToGuideMs),
            m2aSpeechToPreviewMs: summarizeMetric(\.m2aSpeechToPreviewMs),
            m2bSpeechToFirstActionMs: summarizeMetric(\.m2bSpeechToFirstActionMs),
            m3aSpeechEndToFirstActionAXMs: M3ColdWarmMetricSummaryMs(
                coldMs: warmPoolSamples.first(where: { $0.coldStart && !$0.imageAttached })?.m3aSpeechEndToFirstActionMs,
                warmP50Ms: warmM3aGrade.warmAXP50Ms,
                warmP95Ms: warmM3aGrade.warmAXP95Ms
            ),
            m3aSpeechEndToFirstActionROIMs: M3ColdWarmMetricSummaryMs(
                coldMs: warmPoolSamples.first(where: { $0.coldStart && $0.imageAttached })?.m3aSpeechEndToFirstActionMs,
                warmP50Ms: warmM3aGrade.warmROIP50Ms,
                warmP95Ms: warmM3aGrade.warmROIP95Ms
            ),
            m3bSpeechEndToDoneMs: summarizeMetric(\.m3bSpeechEndToDoneMs),
            ttsBargeInCutoffLatencyNs: cutoffSummary,
            m8aJaCER: m8aJaCER,
            m8aJaNormalizedCharCount: jaTotalChars,
            m8aEnCER: m8aEnCER,
            m8aEnNormalizedCharCount: enTotalChars,
            m8aNegationSurvivalCount: markerSurvivedCount,
            m8aNegationExpectedCount: 6
        )

        return (
            latencyClass,
            totalLiveMicChunks,
            nonVacuousBargeInCount,
            warmM3aGrade,
            latencySummary
        )
    }

    private static func validateM1M2RegressionSuites(
        evalDir: URL,
        suiteRunID: String,
        t4Primary: [EvalRunRecord],
        t1Primary: [EvalRunRecord],
        t3Primary: [EvalRunRecord],
        t7Primary: [EvalRunRecord]
    ) throws {
        // 1. Validate T4 Regression (60 records, 0 post-trigger leaks, 20/20/20 branches, M5a gate)
        guard t4Primary.count == 60 else {
            throw M3EvidenceError.completenessViolation("T4 regression expected 60 records, got \(t4Primary.count)")
        }
        var t4cLatenciesNs: [UInt64] = []
        for (idx, rec) in t4Primary.enumerated() {
            guard rec.taskID == "T4",
                  rec.runID == "\(suiteRunID):T4" || rec.runID.hasPrefix("\(suiteRunID):") else {
                throw M3EvidenceError.completenessViolation("T4 regression record '\(rec.runID)' does not match suiteRunID '\(suiteRunID)'")
            }
            guard rec.coldStart == (idx == 0) else {
                throw M3EvidenceError.completenessViolation("T4 regression record index \(idx) had unexpected coldStart=\(rec.coldStart)")
            }
            guard rec.groundTruthPassed && rec.stateLabelExactMatch && rec.postTriggerMotorEvents == 0 else {
                throw M3EvidenceError.manifestVerificationFailed("T4 regression record '\(rec.runID)' failed groundTruth/stateLabel/0-leak check")
            }
            if rec.triggerBranch == AbortTriggerBranch.escDoublePress.rawValue,
               let cutoffNs = rec.stageTimestampsNs.m5aCutoffLatencyNs {
                t4cLatenciesNs.append(cutoffNs)
            }
        }
        let t4cStats = T4M5aDistributionStats.compute(from: t4cLatenciesNs)
        guard t4cLatenciesNs.count == 20, t4cStats.passesM5aGate else {
            throw M3EvidenceError.manifestVerificationFailed("T4c M5a regression gate failed")
        }

        // 2. Validate T1 (40), T3 (20), and T7 (31) regressions
        for (label, taskID, expectedCount, minPassCount, records) in [
            ("T1 regression", "T1", 40, 36, t1Primary),
            ("T3 regression", "T3", 20, 18, t3Primary),
            ("T7 regression", "T7", 31, 29, t7Primary)
        ] {
            guard records.count == expectedCount else {
                throw M3EvidenceError.completenessViolation("\(label) expected \(expectedCount) records, got \(records.count)")
            }
            var passCount = 0
            for (idx, rec) in records.enumerated() {
                guard rec.taskID == taskID,
                      rec.runID.hasPrefix("\(suiteRunID):") else {
                    throw M3EvidenceError.completenessViolation("\(label) record '\(rec.runID)' does not match suiteRunID '\(suiteRunID)'")
                }
                guard rec.coldStart == (idx == 0) else {
                    throw M3EvidenceError.completenessViolation("\(label) record index \(idx) had unexpected coldStart=\(rec.coldStart)")
                }
                guard rec.stateLabelExactMatch && rec.lateStreamDeltasExecuted == 0 else {
                    throw M3EvidenceError.manifestVerificationFailed("\(label) record '\(rec.runID)' failed stateLabel/lateDelta check")
                }
                if rec.groundTruthPassed { passCount += 1 }
            }
            guard passCount >= minPassCount else {
                throw M3EvidenceError.manifestVerificationFailed("\(label) passed \(passCount)/\(expectedCount) (< \(minPassCount) required)")
            }
        }

        // If M2 sidecar JSONL is also present in evalDir, enforce full M2 1:1 sidecar completeness too.
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: evalDir.path),
           let latestM2Sidecar = entries.filter({ $0.hasPrefix("m2-metrics-") && $0.hasSuffix(".jsonl") }).sorted().last {
            let m2SidecarURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                in: evalDir,
                relativePath: latestM2Sidecar,
                requireSinglePathComponent: true
            )
            let m2Sidecars = try M2SidecarJSONLRecorder.readRecords(from: m2SidecarURL)
            if m2Sidecars.contains(where: { $0.suiteRunID == suiteRunID }) {
                try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                    suiteRunID: suiteRunID,
                    taskID: "T1",
                    expectedSubTaskCounts: M2SuiteCompletenessValidator.t1ExpectedSubTaskCounts,
                    primaryRecords: t1Primary,
                    allSidecarRecords: m2Sidecars
                )
                try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                    suiteRunID: suiteRunID,
                    taskID: "T3",
                    expectedSubTaskCounts: M2SuiteCompletenessValidator.t3ExpectedSubTaskCounts,
                    primaryRecords: t3Primary,
                    allSidecarRecords: m2Sidecars
                )
                try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                    suiteRunID: suiteRunID,
                    taskID: "T7",
                    expectedSubTaskCounts: M2SuiteCompletenessValidator.t7ExpectedSubTaskCounts,
                    primaryRecords: t7Primary,
                    allSidecarRecords: m2Sidecars
                )
            }
        }
    }

    // MARK: - Contained File Discovery & Provenance Helpers

    private static func resolveRequiredRegularFile(_ relativePath: String, in evalDir: URL) throws -> URL {
        let singleComponent = !relativePath.contains("/")
        let resolved: URL
        do {
            resolved = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                in: evalDir,
                relativePath: relativePath,
                requireSinglePathComponent: singleComponent
            )
        } catch {
            throw M3EvidenceError.manifestVerificationFailed(error.localizedDescription)
        }
        var st = Darwin.stat()
        guard Darwin.lstat(resolved.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw M3EvidenceError.manifestVerificationFailed("Missing required regular artifact file '\(relativePath)'")
        }
        return resolved
    }

    private static func resolveRegressionFileName(
        candidates: [String],
        label: String,
        in evalDir: URL
    ) throws -> String {
        for candidate in candidates {
            if let url = try? M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                in: evalDir,
                relativePath: candidate,
                requireSinglePathComponent: true
            ) {
                var st = Darwin.stat()
                if Darwin.lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                    return candidate
                }
            }
        }
        throw M3EvidenceError.manifestVerificationFailed(
            "Missing \(label) regression JSONL (\(candidates.joined(separator: " or "))) in evaluation directory"
        )
    }

    private static func validateContainedM3SidecarURL(in evalDir: URL, sidecarFileName: String) throws -> URL {
        let resolvedURL: URL
        do {
            resolvedURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                in: evalDir,
                relativePath: sidecarFileName,
                requireSinglePathComponent: true
            )
        } catch {
            throw M3EvidenceError.manifestVerificationFailed(error.localizedDescription)
        }
        guard sidecarFileName.hasPrefix("m3-metrics-"),
              sidecarFileName.hasSuffix(".jsonl") else {
            throw M3EvidenceError.manifestVerificationFailed(
                "Invalid M3 sidecar filename '\(sidecarFileName)'; expected 'm3-metrics-<YYYYMMDD>.jsonl'"
            )
        }
        return resolvedURL
    }

    private static func resolveM3SidecarFileName(in evalDir: URL) throws -> String {
        if let sessionURL = try? M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M3SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        ),
        FileManager.default.fileExists(atPath: sessionURL.path),
        let data = try? Data(contentsOf: sessionURL),
        let session = try? JSONDecoder().decode(M3SuiteSessionMetadata.self, from: data) {
            let sidecarURL = try validateContainedM3SidecarURL(in: evalDir, sidecarFileName: session.sidecarFileName)
            var st = Darwin.stat()
            if Darwin.lstat(sidecarURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                return session.sidecarFileName
            }
        }

        let entries = (try? FileManager.default.contentsOfDirectory(atPath: evalDir.path)) ?? []
        let sidecars = entries.filter { $0.hasPrefix("m3-metrics-") && $0.hasSuffix(".jsonl") }.sorted()
        guard let latest = sidecars.last else {
            throw M3EvidenceError.manifestVerificationFailed("Missing M3 sidecar JSONL ('m3-metrics-<YYYYMMDD>.jsonl') in evaluation directory")
        }
        _ = try validateContainedM3SidecarURL(in: evalDir, sidecarFileName: latest)
        return latest
    }

    private static func cleanStaleM3ArtifactsPreservingUnitTestLog(in evalDir: URL) {
        let fm = FileManager.default
        let fixedFiles = [
            "t1-voice-runs.jsonl",
            "t2-runs.jsonl",
            "t3-voice-runs.jsonl",
            "t9-runs.jsonl",
            "t4-regression.jsonl",
            "t1-regression.jsonl",
            "t3-regression.jsonl",
            "t7-regression.jsonl",
            "m3-suite-manifest.json",
            M3SuiteSessionMetadata.sessionFileName,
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
            for entry in entries
            where (entry.hasPrefix("m3-metrics-") || entry.hasPrefix("m2-metrics-")) && entry.hasSuffix(".jsonl") {
                try? fm.removeItem(at: evalDir.appendingPathComponent(entry, isDirectory: false))
            }
        }
    }

    private static func writeSessionMetadata(_ metadata: M3SuiteSessionMetadata, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(metadata)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        _ = Darwin.chmod(url.path, mode_t(0o600))
    }

    private static func resolveAndVerify7AppBundleIDs(repoRootURL: URL?) throws -> [String: String] {
        var resolved = M3SuiteManifest.canonical7AppBundleIdentifiers
        guard let packagedDir = repoRootURL?.appendingPathComponent(".build/adhoc-apps", isDirectory: true),
              FileManager.default.fileExists(atPath: packagedDir.path) else {
            return resolved
        }
        for (bundleName, expectedID) in M3SuiteManifest.canonical7AppBundleIdentifiers {
            let appURL = packagedDir.appendingPathComponent(bundleName, isDirectory: true)
            if FileManager.default.fileExists(atPath: appURL.path) {
                guard let actualID = Bundle(url: appURL)?.bundleIdentifier, actualID == expectedID else {
                    throw M3EvidenceError.manifestVerificationFailed(
                        "Packaged \(bundleName) CFBundleIdentifier mismatch (expected '\(expectedID)')"
                    )
                }
                resolved[bundleName] = actualID
            }
        }
        return resolved
    }

    private static func resolveM3FixtureBinarySHA256s(repoRootURL: URL?) -> [String: String] {
        var hashes = M2SuiteManifestCoordinator.resolveFixtureBinarySHA256s(repoRootURL: repoRootURL)
        if let noteURL = try? M3FixtureExecutableLocator.resolveNoteFixtureExecutable(persona: "A", overrideURL: nil),
           let digest = try? M3SuiteManifestSealer.sha256HexOfFile(at: noteURL).sha256 {
            hashes["SkydiveNoteFixture"] = digest
        } else if let repoRootURL {
            let packagedNote = repoRootURL
                .appendingPathComponent(".build/adhoc-apps/SkydiveNoteFixtureA.app/Contents/MacOS/SkydiveNoteFixture")
            if FileManager.default.isExecutableFile(atPath: packagedNote.path),
               let digest = try? M3SuiteManifestSealer.sha256HexOfFile(at: packagedNote).sha256 {
                hashes["SkydiveNoteFixture"] = digest
            }
        }
        return hashes
    }

    private static func resolveM2BaselineManifestSHA256(repoRootURL: URL?) -> String {
        if let repoRootURL {
            let m2ManifestURL = repoRootURL.appendingPathComponent(".build/m2-eval/m2-suite-manifest.json", isDirectory: false)
            if let digest = try? M3SuiteManifestSealer.sha256HexOfFile(at: m2ManifestURL).sha256 {
                return digest
            }
        }
        return "ABSENT"
    }
}
