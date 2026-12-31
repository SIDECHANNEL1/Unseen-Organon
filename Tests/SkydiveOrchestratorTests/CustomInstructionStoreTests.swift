import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveOrchestrator
import SkydiveProviders
import XCTest
import os

// MARK: - Isolated Test Doubles for Custom Instructions Coordinator Integration

private actor CustomRuleTestPerception: PerceptionCapturing {
    private var frontmostBundleID: String
    private var candidates: [CandidateElement]

    init(
        frontmostBundleID: String = "app.skydive.chart-fixture",
        candidates: [CandidateElement] = []
    ) {
        self.frontmostBundleID = frontmostBundleID
        self.candidates = candidates
    }

    func setFrontmost(bundleID: String, candidates: [CandidateElement] = []) {
        self.frontmostBundleID = bundleID
        self.candidates = candidates
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        let stamped = candidates.map { item -> CandidateElement in
            var copy = item
            copy.snapshotEpoch = epoch
            return copy
        }
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: epoch * 100,
            frontmostPID: 5150,
            frontmostBundleID: frontmostBundleID,
            frontmostAppName: "FixtureApp",
            windowID: 42,
            windowTitle: "Fixture Window",
            isPartialSnapshot: false,
            candidates: stamped
        )
    }
}

private final class CustomRuleRecordingBackend: ModelBackend, Sendable {
    let id: BackendID = .openAICompatible(endpointID: UUID())
    let latencyClass: BackendLatencyClass = .classADirectAPI
    private let requestsLock = OSAllocatedUnfairLock<[DecisionRequest]>(initialState: [])

    func receivedRequests() -> [DecisionRequest] {
        requestsLock.withLock { $0 }
    }

    func probeReadiness() async -> BackendReadiness {
        .ready
    }

    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 16_384,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var modalities: Set<TransmittedModality> = [
            .systemPrompt,
            .userTranscript,
            .axOcrCandidates
        ]
        if activeCustomRuleCount > 0 {
            modalities.insert(.customInstructions)
        }
        if imageAttached {
            modalities.insert(.stillImageROI)
        }
        return ProvenanceBadge(
            brainLabel: "OpenAI-Compatible -> api.example.test",
            payerLabel: "User API Key",
            transmittedModalities: modalities,
            transmitsExternally: true,
            activeCustomRuleCount: activeCustomRuleCount
        )
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        ContextBudgeter.estimateTokensHeuristically(for: payload)
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        requestsLock.withLock { $0.append(request) }
        return AsyncThrowingStream { continuation in
            continuation.yield(
                .completed(
                    StepDecision(mode: .done, replyText: "確認しました。"),
                    promptTokens: 180
                )
            )
            continuation.finish()
        }
    }

    func cancelActiveTurn() async {}
}

private actor NoOpCustomRuleMotor: MotorExecuting {
    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        .failed("Not used")
    }

    func setComposerMotorHold(_ isHeld: Bool) async {}

    func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?],
        snapshotEpoch: UInt64,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken,
        onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
    ) async -> [MotorDispatchRecord] {
        []
    }

    func drainDispatchLog() async -> [MotorDispatchRecord] {
        []
    }
}

private struct AllGrantedCustomRulePermissions: PermissionChecking, Sendable {
    func isGranted(_ kind: PermissionKind) -> Bool { true }
    func hasAudioInputDevice() -> Bool { true }
    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

// MARK: - CustomInstructionStoreTests

final class CustomInstructionStoreTests: XCTestCase {
    private func makeScratchDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-custom-rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    private func writeRaw0600File(_ data: Data, to url: URL) throws {
        let path = url.path
        _ = Darwin.unlink(path)
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else {
            throw CustomInstructionValidationError.storageFailure("Failed to open test file")
        }
        defer { _ = Darwin.close(fd) }
        XCTAssertEqual(Darwin.fchmod(fd, mode_t(0o600)), 0)
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress, rawBuf.count > 0 else { return }
            let written = Darwin.write(fd, base, rawBuf.count)
            XCTAssertEqual(written, rawBuf.count)
        }
    }

    func testAtomic0600PersistenceRejectsSymlinksWrongUIDAndGroupWorldPermissions() async throws {
        let scratchDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let nestedDir = scratchDir.appendingPathComponent("Skydive", isDirectory: true)
        let fileURL = nestedDir.appendingPathComponent("custom-instructions.json", isDirectory: false)
        let store = CustomInstructionStore(fileURL: fileURL)

        // 1. Fresh store returns `[]` with `nil` load error and creates `0700` dir + `0600` regular file atomically on save.
        let initial = try await store.loadRules()
        XCTAssertTrue(initial.isEmpty)
        let initialErr = await store.lastLoadError()
        XCTAssertNil(initialErr)

        let savedGlobal = try await store.createRule(
            scope: .allApps,
            appDisplayName: nil,
            instructionText: "Default note app is SkydiveNoteFixtureA",
            isEnabled: true
        )
        let savedPerApp = try await store.createRule(
            scope: .perApp(bundleIdentifier: "app.skydive.chart-fixture"),
            appDisplayName: "SkydiveChartFixture",
            instructionText: "Place chart legends on the top unless specified",
            isEnabled: true
        )

        var dirStat = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(nestedDir.path, &dirStat), 0)
        XCTAssertEqual(UInt16(dirStat.st_mode & 0o777), 0o700)

        var fileStat = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(fileURL.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(UInt16(fileStat.st_mode & 0o777), 0o600)

        // Reload via a second store instance to verify round-trip persistence.
        let reloadedStore = CustomInstructionStore(fileURL: fileURL)
        let reloadedRules = try await reloadedStore.loadRules()
        XCTAssertEqual(reloadedRules.map(\.id), [savedGlobal.id, savedPerApp.id])

        // 2. Wrong owner UID fails closed on both load (`0` rules) and mutation.
        let wrongUIDStore = CustomInstructionStore(
            fileURL: fileURL,
            expectedUIDProvider: { Darwin.geteuid() &+ 777 }
        )
        let wrongUIDLoaded = try await wrongUIDStore.loadRules()
        XCTAssertTrue(wrongUIDLoaded.isEmpty)
        let wrongUIDError = await wrongUIDStore.lastLoadError()
        XCTAssertNotNil(wrongUIDError)
        do {
            _ = try await wrongUIDStore.createRule(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: "Should not overwrite foreign UID file",
                isEnabled: true
            )
            XCTFail("Expected wrong-UID write to throw")
        } catch let error as CustomInstructionValidationError {
            if case .storageFailure(let detail) = error {
                XCTAssertTrue(detail.contains("UID"))
            } else {
                XCTFail("Expected .storageFailure for wrong UID, got \(error)")
            }
        }

        // 3. Group/world readable permissions (`0644`, `(mode & 0o177) != 0`) fail closed on load (`0` untrusted rules).
        XCTAssertEqual(Darwin.chmod(fileURL.path, mode_t(0o644)), 0)
        let worldReadableLoaded = try await reloadedStore.loadRules()
        XCTAssertTrue(worldReadableLoaded.isEmpty)
        let permError = await reloadedStore.lastLoadError()
        if case .storageFailure(let detail)? = permError {
            XCTAssertTrue(detail.contains("0644") || detail.contains("0600"))
        } else {
            XCTFail("Expected .storageFailure on 0644 permissions, got \(String(describing: permError))")
        }
        XCTAssertEqual(Darwin.chmod(fileURL.path, mode_t(0o600)), 0)

        // 4. Symbolic link at target path is rejected on both read (`loadRules() == []`) and write (`createRule` throws).
        let targetCopyURL = scratchDir.appendingPathComponent("real-target.json", isDirectory: false)
        try FileManager.default.moveItem(at: fileURL, to: targetCopyURL)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: targetCopyURL)

        let symlinkLoaded = try await store.loadRules()
        XCTAssertTrue(symlinkLoaded.isEmpty)
        let symlinkLoadError = await store.lastLoadError()
        if case .storageFailure(let detail)? = symlinkLoadError {
            XCTAssertTrue(detail.lowercased().contains("symbolic link"))
        } else {
            XCTFail("Expected symlink .storageFailure, got \(String(describing: symlinkLoadError))")
        }

        do {
            _ = try await store.createRule(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: "Must never follow symlink",
                isEnabled: true
            )
            XCTFail("Expected symlink write to fail closed")
        } catch let error as CustomInstructionValidationError {
            if case .storageFailure(let detail) = error {
                XCTAssertTrue(detail.lowercased().contains("symbolic link"))
            } else {
                XCTFail("Expected symlink .storageFailure, got \(error)")
            }
        }
    }

    func testCorruptJSONOversizeFileAndUnsupportedSchemaFailClosedWithZeroRulesInjectedAndTypedLastLoadError() async throws {
        let scratchDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratchDir) }
        let fileURL = scratchDir.appendingPathComponent("custom-instructions.json", isDirectory: false)

        // 1. Corrupt JSON fails closed with `[]` and typed `.storageFailure` surfaced into `SessionCoordinator`.
        try writeRaw0600File(Data("{ corrupt json".utf8), to: fileURL)
        let corruptStore = CustomInstructionStore(fileURL: fileURL)
        let corruptRules = try await corruptStore.loadRules()
        XCTAssertTrue(corruptRules.isEmpty)
        let corruptLoadError = await corruptStore.lastLoadError()
        XCTAssertNotNil(corruptLoadError)

        let backend = CustomRuleRecordingBackend()
        let coordinator = SessionCoordinator(
            perception: CustomRuleTestPerception(),
            backend: backend,
            motorExecutor: NoOpCustomRuleMotor(),
            permissionChecker: AllGrantedCustomRulePermissions(),
            customInstructionStore: CustomInstructionStore(fileURL: fileURL)
        )
        await coordinator.submitUserText("状態を確認して")
        XCTAssertEqual(backend.receivedRequests().count, 1)
        XCTAssertEqual(backend.receivedRequests().first?.payload.activeCustomRules, [])
        let surfacedValidation = await coordinator.currentCustomInstructionValidationMessage()
        XCTAssertNotNil(surfacedValidation)

        // 2. Unsupported `schemaVersion` fails closed with `[]` and typed `lastLoadError()`.
        try writeRaw0600File(
            Data(#"{"schemaVersion":99,"rules":[]}"#.utf8),
            to: fileURL
        )
        let schemaStore = CustomInstructionStore(fileURL: fileURL)
        let schemaRules = try await schemaStore.loadRules()
        XCTAssertTrue(schemaRules.isEmpty)
        let schemaError = await schemaStore.lastLoadError()
        if case .storageFailure(let detail)? = schemaError {
            XCTAssertTrue(detail.contains("99"))
        } else {
            XCTFail("Expected unsupported schemaVersion error, got \(String(describing: schemaError))")
        }

        // 3. Oversize file (> 262,144 bytes) fails closed before JSON parsing.
        let oversizePayload = Data(repeating: 0x20, count: CustomInstructionStore.maxFileBytes + 512)
        try writeRaw0600File(oversizePayload, to: fileURL)
        let oversizeStore = CustomInstructionStore(fileURL: fileURL)
        let oversizeRules = try await oversizeStore.loadRules()
        XCTAssertTrue(oversizeRules.isEmpty)
        let oversizeError = await oversizeStore.lastLoadError()
        if case .storageFailure(let detail)? = oversizeError {
            XCTAssertTrue(detail.contains("\(CustomInstructionStore.maxFileBytes)"))
        } else {
            XCTFail("Expected maxFileBytes error, got \(String(describing: oversizeError))")
        }
    }

    func testSaveEditAndEnableEnforce200TokenHardCapWithZeroDiskMutationOnOverflow() async throws {
        let scratchDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratchDir) }
        let fileURL = scratchDir.appendingPathComponent("custom-instructions.json", isDirectory: false)
        let store = CustomInstructionStore(fileURL: fileURL)

        let baselineRule = try await store.createRule(
            scope: .allApps,
            appDisplayName: nil,
            instructionText: "Default note app is SkydiveNoteFixtureA",
            isEnabled: true
        )
        let baselineBudget = try await store.currentBudget()
        XCTAssertTrue(baselineBudget.isWithinBudget)
        XCTAssertGreaterThan(baselineBudget.enabledTotalTokens, 0)
        XCTAssertLessThan(baselineBudget.enabledTotalTokens, 40)
        let baselineBytesOnDisk = try Data(contentsOf: fileURL)

        // 1. Pinned 836-char ASCII overflow rule (`228` tokens > `200`) rejected before disk mutation.
        let pinnedASCIIOverflow = String(repeating: "Prefer concise ISO-8601 chart labels; ", count: 22)
        do {
            _ = try await store.createRule(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: pinnedASCIIOverflow,
                isEnabled: true
            )
            XCTFail("Expected 228-token ASCII rule to fail 200-token hard cap")
        } catch let error as CustomInstructionValidationError {
            if case .tokenBudgetExceeded(let projected, let cap) = error {
                XCTAssertEqual(cap, 200)
                XCTAssertEqual(projected, baselineBudget.enabledTotalTokens + 228)
            } else {
                XCTFail("Expected .tokenBudgetExceeded, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), baselineBytesOnDisk)

        // 2. Pinned 210-char CJK overflow rule (`246` tokens > `200`) rejected before disk mutation.
        let pinnedCJKOverflow = String(repeating: "あ", count: 210)
        do {
            _ = try await store.createRule(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: pinnedCJKOverflow,
                isEnabled: true
            )
            XCTFail("Expected 246-token CJK rule to fail 200-token hard cap")
        } catch let error as CustomInstructionValidationError {
            if case .tokenBudgetExceeded(let projected, let cap) = error {
                XCTAssertEqual(cap, 200)
                XCTAssertEqual(projected, baselineBudget.enabledTotalTokens + 246)
            } else {
                XCTFail("Expected .tokenBudgetExceeded, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), baselineBytesOnDisk)

        // 3. Edit overflow on `updateRule` leaves disk untouched.
        var editedOverflow = baselineRule
        editedOverflow.instructionText = pinnedASCIIOverflow
        do {
            _ = try await store.updateRule(editedOverflow)
            XCTFail("Expected updateRule overflow to throw .tokenBudgetExceeded")
        } catch let error as CustomInstructionValidationError {
            if case .tokenBudgetExceeded(let projected, let cap) = error {
                XCTAssertEqual(cap, 200)
                XCTAssertEqual(projected, 228)
            } else {
                XCTFail("Expected .tokenBudgetExceeded, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), baselineBytesOnDisk)

        // 4. Saving a disabled 185-token rule succeeds (`enabledTotalTokens` unchanged <= 200),
        //    but toggling `setRuleEnabled(..., isEnabled: true)` fails closed without mutating disk!
        let largeDisabledBody = String(repeating: "あ", count: 155) // ~184 tokens on its own
        let disabledRule = try await store.createRule(
            scope: .perApp(bundleIdentifier: "app.skydive.chart-fixture"),
            appDisplayName: "Chart",
            instructionText: largeDisabledBody,
            isEnabled: false
        )
        let bytesWithDisabledRule = try Data(contentsOf: fileURL)

        do {
            _ = try await store.setRuleEnabled(id: disabledRule.id, isEnabled: true)
            XCTFail("Expected enabling rule past 200-token cap to fail closed")
        } catch let error as CustomInstructionValidationError {
            if case .tokenBudgetExceeded(let projected, let cap) = error {
                XCTAssertEqual(cap, 200)
                XCTAssertGreaterThan(projected, 200)
            } else {
                XCTFail("Expected .tokenBudgetExceeded, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), bytesWithDisabledRule)
        let rulesAfterFailedEnable = try await store.loadRules()
        XCTAssertEqual(rulesAfterFailedEnable.first(where: { $0.id == disabledRule.id })?.isEnabled, false)
    }

    func testAnchoredSecretPatternsRejectRealKeysWithoutFalsePositivesOnTaskBasedRiskFreeOrBearerTokenProseAndNeverEchoSecret() async throws {
        let scratchDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratchDir) }
        let fileURL = scratchDir.appendingPathComponent("custom-instructions.json", isDirectory: false)
        let store = CustomInstructionStore(fileURL: fileURL)

        let syntheticSecrets: [(category: String, secretToken: String, wrappedText: String)] = [
            (
                category: "api_key_sk",
                secretToken: "sk-" + "proj-" + "Zx9Qp2Lm8Vn4Kr7Ty1Wb5Hc3Jd",
                wrappedText: "Use key " + "sk-" + "proj-" + "Zx9Qp2Lm8Vn4Kr7Ty1Wb5Hc3Jd" + " for requests"
            ),
            (
                category: "google_api_key",
                secretToken: "AIza" + "SyD9mK4pL2vN8qR5tW1xY7zB3cF6hJ0kM2n",
                wrappedText: "Google token: " + "AIza" + "SyD9mK4pL2vN8qR5tW1xY7zB3cF6hJ0kM2n"
            ),
            (
                category: "github_token",
                secretToken: "ghp_" + "AbCdEfGhIjKlMnOpQrStUvWxYz012345",
                wrappedText: "Auth with " + "ghp_" + "AbCdEfGhIjKlMnOpQrStUvWxYz012345"
            ),
            (
                category: "slack_token",
                secretToken: "xoxb-" + "1234567890-0987654321-AbCdEfGhIjKl",
                wrappedText: "Bot token=" + "xoxb-" + "1234567890-0987654321-AbCdEfGhIjKl"
            ),
            (
                category: "bearer_token",
                secretToken: "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.payload98765",
                wrappedText: "Send header Bearer " + "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.payload98765"
            )
        ]

        for sample in syntheticSecrets {
            XCTAssertEqual(
                CustomInstructionStore.detectProhibitedSecretCategory(in: sample.wrappedText),
                sample.category
            )
            do {
                _ = try await store.createRule(
                    scope: .allApps,
                    appDisplayName: nil,
                    instructionText: sample.wrappedText,
                    isEnabled: true
                )
                XCTFail("Expected secret category \(sample.category) to be rejected")
            } catch let error as CustomInstructionValidationError {
                XCTAssertEqual(error, .prohibitedSecretLiteralDetected(category: sample.category))
                let message = error.localizedDescription
                XCTAssertTrue(message.contains(sample.category))
                XCTAssertFalse(
                    message.contains(sample.secretToken),
                    "Error message must NEVER echo pasted secret characters"
                )
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // Ordinary prose containing "sk-" inside words ("task-based", "desk-lamp", "risk-free", "ask-first")
        // or "Bearer token" prose must produce 0 false positives.
        let safeProseSamples = [
            "Prefer task-based summaries, desk-lamp dark themes, risk-free previews, and ask-first confirmation.",
            "Document OAuth flows using Bearer token headers rather than basic passwords.",
            "Keep GitHub PR titles concise and Slack notifications brief."
        ]

        for prose in safeProseSamples {
            XCTAssertNil(CustomInstructionStore.detectProhibitedSecretCategory(in: prose))
        }

        let createdProseRule = try await store.createRule(
            scope: .allApps,
            appDisplayName: nil,
            instructionText: safeProseSamples[0] + " " + safeProseSamples[1],
            isEnabled: true
        )
        XCTAssertTrue(createdProseRule.isEnabled)
    }

    func testResolvesEnabledGlobalAndMatchingPerAppRulesInByteStablePrefixOrder() async throws {
        let scratchDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratchDir) }
        let fileURL = scratchDir.appendingPathComponent("custom-instructions.json", isDirectory: false)
        let store = CustomInstructionStore(fileURL: fileURL)

        let global1 = try await store.createRule(
            scope: .allApps,
            appDisplayName: nil,
            instructionText: "Default note app is SkydiveNoteFixtureA",
            isEnabled: true
        )
        let chartEnabled = try await store.createRule(
            scope: .perApp(bundleIdentifier: "app.skydive.chart-fixture"),
            appDisplayName: "SkydiveChartFixture",
            instructionText: "Place chart legends on the top unless specified",
            isEnabled: true
        )
        let chartDisabled = try await store.createRule(
            scope: .perApp(bundleIdentifier: "app.skydive.chart-fixture"),
            appDisplayName: "SkydiveChartFixture",
            instructionText: "Disabled chart rule should never transmit",
            isEnabled: false
        )
        let notePerApp = try await store.createRule(
            scope: .perApp(bundleIdentifier: "app.skydive.note-fixture-a"),
            appDisplayName: "SkydiveNoteFixtureA",
            instructionText: "Prefix note titles with ISO date",
            isEnabled: true
        )
        let global2 = try await store.createRule(
            scope: .allApps,
            appDisplayName: nil,
            instructionText: "Reply in concise Japanese when possible",
            isEnabled: true
        )

        // 1. On `app.skydive.chart-fixture`, enabled Global rules come first in sortOrder, followed by matching enabled Per-App rules;
        //    disabled rules and non-matching `note-fixture-a` Per-App rules are excluded.
        let resolvedForChart = try await store.resolveActivePromptRules(
            frontmostBundleID: "APP.SKYDIVE.CHART-FIXTURE",
            targetBundleIDsInUtterance: []
        )
        XCTAssertEqual(resolvedForChart.map(\.id), [global1.id, global2.id, chartEnabled.id])
        XCTAssertFalse(resolvedForChart.contains(where: { $0.id == chartDisabled.id }))
        XCTAssertFalse(resolvedForChart.contains(where: { $0.id == notePerApp.id }))
        XCTAssertEqual(
            resolvedForChart.map(\.formattedPromptRuleLine),
            [
                "[Global] Default note app is SkydiveNoteFixtureA",
                "[Global] Reply in concise Japanese when possible",
                "[Per-App: app.skydive.chart-fixture] Place chart legends on the top unless specified"
            ]
        )

        // 2. Reordering `global2` ahead of `global1` updates the byte-stable prefix deterministically.
        _ = try await store.reorderRules(
            orderedIDs: [global2.id, global1.id, chartEnabled.id, chartDisabled.id, notePerApp.id]
        )
        let reorderedForChart = try await store.resolveActivePromptRules(
            frontmostBundleID: "app.skydive.chart-fixture",
            targetBundleIDsInUtterance: []
        )
        XCTAssertEqual(reorderedForChart.map(\.id), [global2.id, global1.id, chartEnabled.id])

        let rendered = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                activeCustomRules: reorderedForChart.map(\.formattedPromptRuleLine),
                stepHistorySummary: [],
                userUtterance: "棒グラフに変えて凡例も整えて",
                candidates: []
            )
        )
        XCTAssertTrue(rendered.globalRulesSection.contains("1. [Global] Reply in concise Japanese when possible"))
        XCTAssertTrue(rendered.globalRulesSection.contains("2. [Global] Default note app is SkydiveNoteFixtureA"))
        XCTAssertTrue(rendered.perAppRulesSection.contains("1. [Per-App: app.skydive.chart-fixture] Place chart legends on the top unless specified"))
    }

    @MainActor
    func testDisableEditAndDeleteImmediatelyScrubRulesFromTurnInspectorBufferProvenanceBadgeAndPromptPayload() async throws {
        let scratchDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratchDir) }
        let fileURL = scratchDir.appendingPathComponent("custom-instructions.json", isDirectory: false)
        let store = CustomInstructionStore(fileURL: fileURL)

        let perception = CustomRuleTestPerception(
            frontmostBundleID: "app.skydive.chart-fixture",
            candidates: (1...9).map { idx in
                CandidateElement(
                    id: "#e\(idx)",
                    snapshotEpoch: 1,
                    pid: 5150,
                    bundleID: "app.skydive.chart-fixture",
                    windowID: 42,
                    role: "AXButton",
                    title: "Control \(idx)",
                    enabled: true,
                    focused: false,
                    screenRectPt: CGRect(x: CGFloat(100 + idx * 44), y: 140, width: 40, height: 24)
                )
            }
        )
        let backend = CustomRuleRecordingBackend()
        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: NoOpCustomRuleMotor(),
            permissionChecker: AllGrantedCustomRulePermissions(),
            customInstructionStore: store
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        let session: any SessionCoordinating = uiStore
        await session.flushPendingCoordinatorCommands()

        // 1. Create Global + Per-App rules through `SessionCoordinating`.
        session.createCustomInstruction(
            scope: .allApps,
            appDisplayName: nil,
            instructionText: "Default note app is SkydiveNoteFixtureA",
            isEnabled: true
        )
        session.createCustomInstruction(
            scope: .perApp(bundleIdentifier: "app.skydive.chart-fixture"),
            appDisplayName: "SkydiveChartFixture",
            instructionText: "Place chart legends on the top unless specified",
            isEnabled: true
        )
        await session.flushPendingCoordinatorCommands()
        XCTAssertEqual(session.customInstructionRules.count, 2)
        XCTAssertNil(session.customInstructionValidationMessage)

        let globalRule = session.customInstructionRules[0]
        let chartRule = session.customInstructionRules[1]

        // 2. Run Turn 1 on `app.skydive.chart-fixture`: both rules transmit and populate Provenance + TurnInspectorBuffer.
        session.submitUserText("Control 1 を確認")
        await session.flushPendingCoordinatorCommands()

        XCTAssertEqual(backend.receivedRequests().count, 1)
        XCTAssertEqual(backend.receivedRequests()[0].payload.activeCustomRules.count, 2)
        XCTAssertEqual(session.provenanceBadge.activeCustomRuleCount, 2)
        XCTAssertEqual(session.provenanceBadge.formattedSentSummary, "Text + 2 Custom Rules + AX/OCR")
        XCTAssertEqual(session.turnInspectorEntries.count, 1)
        XCTAssertEqual(session.turnInspectorEntries[0].activeCustomRules.count, 2)
        XCTAssertEqual(session.turnInspectorEntries[0].activeCustomRuleCount, 2)

        // 3. Disable `chartRule` -> IMMEDIATELY updates ProvenanceBadge and scrubs TurnInspectorBuffer BEFORE Turn 2 runs.
        session.setCustomInstructionEnabled(id: chartRule.id, isEnabled: false)
        await session.flushPendingCoordinatorCommands()

        XCTAssertEqual(session.provenanceBadge.activeCustomRuleCount, 1)
        XCTAssertEqual(session.provenanceBadge.formattedSentSummary, "Text + 1 Custom Rule + AX/OCR")
        XCTAssertEqual(
            session.turnInspectorEntries[0].activeCustomRules,
            ["[Global] Default note app is SkydiveNoteFixtureA"]
        )
        XCTAssertEqual(session.turnInspectorEntries[0].activeCustomRuleCount, 1)

        // 4. Inline-edit `globalRule` -> IMMEDIATELY scrubs the superseded rule text from Turn 1's buffered inspector entry,
        //    and Turn 2 transmits only the updated Global rule.
        var editedGlobal = globalRule
        editedGlobal.instructionText = "Default note app is SkydiveNoteFixtureB"
        session.updateCustomInstruction(editedGlobal)
        await session.flushPendingCoordinatorCommands()

        XCTAssertTrue(session.turnInspectorEntries[0].activeCustomRules.isEmpty)
        XCTAssertEqual(session.turnInspectorEntries[0].activeCustomRuleCount, 0)

        session.submitUserText("Control 2 を確認")
        await session.flushPendingCoordinatorCommands()
        XCTAssertEqual(backend.receivedRequests().count, 2)
        XCTAssertEqual(
            backend.receivedRequests()[1].payload.activeCustomRules,
            ["[Global] Default note app is SkydiveNoteFixtureB"]
        )
        XCTAssertEqual(
            session.turnInspectorEntries.last?.activeCustomRules,
            ["[Global] Default note app is SkydiveNoteFixtureB"]
        )

        // 5. Delete all rules -> IMMEDIATELY drops ProvenanceBadge to 0 ("Text + AX/OCR") and scrubs all buffered inspector entries.
        for rule in session.customInstructionRules {
            session.deleteCustomInstruction(id: rule.id)
        }
        await session.flushPendingCoordinatorCommands()

        XCTAssertTrue(session.customInstructionRules.isEmpty)
        XCTAssertEqual(session.customInstructionBudget.enabledTotalTokens, 0)
        XCTAssertEqual(session.provenanceBadge.activeCustomRuleCount, 0)
        XCTAssertEqual(session.provenanceBadge.formattedSentSummary, "Text + AX/OCR")
        XCTAssertTrue(
            session.turnInspectorEntries.allSatisfy {
                $0.activeCustomRules.isEmpty && $0.activeCustomRuleCount == 0
            }
        )

        session.submitUserText("Control 3 を確認")
        await session.flushPendingCoordinatorCommands()
        XCTAssertEqual(backend.receivedRequests().count, 3)
        XCTAssertEqual(backend.receivedRequests()[2].payload.activeCustomRules, [])
    }

    func testHardTokenCapClampsCallerOverrideTo200Tokens() async throws {
        let scratchDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratchDir) }
        let fileURL = scratchDir.appendingPathComponent("custom-instructions.json", isDirectory: false)

        let diskStore = CustomInstructionStore(fileURL: fileURL, hardTokenCap: 500)
        let diskBudget = try await diskStore.currentBudget()
        XCTAssertEqual(diskBudget.hardCapTokens, 200)

        let memoryStore = InMemoryCustomInstructionStore(hardTokenCap: 500)
        let memoryBudget = try await memoryStore.currentBudget()
        XCTAssertEqual(memoryBudget.hardCapTokens, 200)

        let overflowCJK = String(repeating: "あ", count: 210)
        do {
            _ = try await diskStore.createRule(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: overflowCJK,
                isEnabled: true
            )
            XCTFail("Expected clamped 200-token cap to reject >200 token rule on disk store")
        } catch let error as CustomInstructionValidationError {
            if case .tokenBudgetExceeded(_, let cap) = error {
                XCTAssertEqual(cap, 200)
            } else {
                XCTFail("Expected .tokenBudgetExceeded, got \(error)")
            }
        }

        do {
            _ = try await memoryStore.createRule(
                scope: .allApps,
                appDisplayName: nil,
                instructionText: overflowCJK,
                isEnabled: true
            )
            XCTFail("Expected clamped 200-token cap to reject >200 token rule on in-memory store")
        } catch let error as CustomInstructionValidationError {
            if case .tokenBudgetExceeded(_, let cap) = error {
                XCTAssertEqual(cap, 200)
            } else {
                XCTFail("Expected .tokenBudgetExceeded, got \(error)")
            }
        }
    }
}
