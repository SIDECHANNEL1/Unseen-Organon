import CoreGraphics
import Foundation
import SkydiveCore
import XCTest
import os

final class SessionStatePresentationTests: XCTestCase {
    func testControlLabelTextCanonicalStripsOuterBracketsTrimsAndIsIdempotent() {
        let bracketedPairs: [(raw: String, expected: String)] = [
            ("[ Resume ]", "Resume"),
            ("  [ Start with Text Only ]  ", "Start with Text Only"),
            ("[ \u{2191} ]", "\u{2191}"),
            ("[ \u{2193} ]", "\u{2193}"),
            ("[ Select Model\u{2026} ]", "Select Model\u{2026}"),
            ("[ Switch to Text (\u{2318}D) ]", "Switch to Text (\u{2318}D)"),
            ("[ + Add Custom OpenAI-Compatible URL ]", "+ Add Custom OpenAI-Compatible URL"),
            ("[Resume]", "Resume"),
            ("Resume", "Resume"),
            ("  Stop  ", "Stop"),
            ("Voice Mode (\u{2318}D)", "Voice Mode (\u{2318}D)"),
            ("[ Brain: Apple FM ] [ Payer: Local ]", "[ Brain: Apple FM ] [ Payer: Local ]")
        ]

        for pair in bracketedPairs {
            let once = ControlLabelText.canonical(pair.raw)
            let twice = ControlLabelText.canonical(once)
            XCTAssertEqual(once, pair.expected, "Canonical mismatch for '\(pair.raw)'")
            XCTAssertEqual(twice, once, "ControlLabelText.canonical must be idempotent for '\(pair.raw)'")
        }

        let allInlineControls: [InlineControlID] = [
            .composer,
            .modalityToggle(target: .voice),
            .modalityToggle(target: .text),
            .muteMic,
            .unmuteMic,
            .modelSelector,
            .stopPink,
            .stopInline,
            .approveOnce,
            .cancelReview,
            .resume,
            .resumeTaskOnlyMuted,
            .selectModel,
            .recheckReadiness,
            .openSystemSettings,
            .openPrivacySettings,
            .signInOrUpdateKey,
            .installSpeechPack,
            .switchToTextCmdD
        ]
        for control in allInlineControls {
            XCTAssertFalse(control.label.hasPrefix("["), "Unexpected leading bracket in \(control.label)")
            XCTAssertFalse(control.label.hasSuffix("]"), "Unexpected trailing bracket in \(control.label)")
            XCTAssertEqual(ControlLabelText.canonical(control.label), control.label)
        }
    }

    private struct CanonicalRowCase {
        let rowNumber: Int
        let state: SessionState
        let modality: InputModality
        let expectedPill: String
        let expectedBannerTitle: String?
        let expectedControls: [InlineControlID]
        let expectedControlLabels: [String]
    }

    func testAll21CanonicalRowsMatchDesignSection6_2ByteForByte() {
        let canonical21Rows: [CanonicalRowCase] = [
            // 1. .idle
            CanonicalRowCase(
                rowNumber: 1,
                state: .idle,
                modality: .text,
                expectedPill: "Idle",
                expectedBannerTitle: nil,
                expectedControls: [.composer, .modalityToggle(target: .voice), .modelSelector],
                expectedControlLabels: ["Composer", "Voice Mode (⌘D)", "Model"]
            ),
            // 2. .listening
            CanonicalRowCase(
                rowNumber: 2,
                state: .listening,
                modality: .voice,
                expectedPill: "Listening",
                expectedBannerTitle: nil,
                expectedControls: [.composer, .muteMic, .modalityToggle(target: .text), .modelSelector],
                expectedControlLabels: ["Composer", "Mute Mic", "Text Mode (⌘D)", "Model"]
            ),
            // 3. .muted
            CanonicalRowCase(
                rowNumber: 3,
                state: .muted,
                modality: .voice,
                expectedPill: "Muted",
                expectedBannerTitle: nil,
                expectedControls: [.composer, .unmuteMic, .modalityToggle(target: .text), .modelSelector],
                expectedControlLabels: ["Composer", "Unmute Mic", "Text Mode (⌘D)", "Model"]
            ),
            // 4. .thinking
            CanonicalRowCase(
                rowNumber: 4,
                state: .thinking,
                modality: .voice,
                expectedPill: "Thinking",
                expectedBannerTitle: nil,
                expectedControls: [.stopPink, .muteMic],
                expectedControlLabels: ["Stop", "Mute Mic"]
            ),
            // 5. .acting
            CanonicalRowCase(
                rowNumber: 5,
                state: .acting,
                modality: .voice,
                expectedPill: "Acting",
                expectedBannerTitle: nil,
                expectedControls: [.stopPink, .muteMic],
                expectedControlLabels: ["Stop", "Mute Mic"]
            ),
            // 6. .awaitingApproval
            CanonicalRowCase(
                rowNumber: 6,
                state: .awaitingApproval,
                modality: .text,
                expectedPill: "Review Required",
                expectedBannerTitle: "Confirm High-Consequence Action",
                expectedControls: [.approveOnce, .cancelReview],
                expectedControlLabels: ["Approve Once", "Cancel"]
            ),
            // 7. .paused(.manualTakeover)
            CanonicalRowCase(
                rowNumber: 7,
                state: .paused(.manualTakeover),
                modality: .text,
                expectedPill: "Paused: Takeover",
                expectedBannerTitle: "Manual input detected — task paused.",
                expectedControls: [.resume, .stopInline],
                expectedControlLabels: ["Resume", "Stop"]
            ),
            // 8. .paused(.modelChanged)
            CanonicalRowCase(
                rowNumber: 8,
                state: .paused(.modelChanged),
                modality: .text,
                expectedPill: "Paused: Model Changed",
                expectedBannerTitle: "Model changed — review destination, then resume.",
                expectedControls: [.resume, .stopInline],
                expectedControlLabels: ["Resume", "Stop"]
            ),
            // 9. .paused(.visionUnsupported)
            CanonicalRowCase(
                rowNumber: 9,
                state: .paused(.visionUnsupported),
                modality: .text,
                expectedPill: "Paused: Vision Unsupported",
                expectedBannerTitle: "Selected Model Has No Image Input (Visual Step Blocked)",
                expectedControls: [.selectModel, .stopInline],
                expectedControlLabels: ["Select Model…", "Stop"]
            ),
            // 10. .paused(.modelUnavailable(.modelNotReady))
            CanonicalRowCase(
                rowNumber: 10,
                state: .paused(.modelUnavailable(.modelNotReady)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Apple Foundation Model Not Ready (modelNotReady)",
                expectedControls: [.recheckReadiness, .selectModel],
                expectedControlLabels: ["Re-check Readiness", "Select Model…"]
            ),
            // 11. .paused(.modelUnavailable(.appleIntelligenceNotEnabled))
            CanonicalRowCase(
                rowNumber: 11,
                state: .paused(.modelUnavailable(.appleIntelligenceNotEnabled)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Apple Intelligence Disabled (appleIntelligenceNotEnabled)",
                expectedControls: [.openSystemSettings, .selectModel],
                expectedControlLabels: ["Open System Settings", "Select Model…"]
            ),
            // 12. .paused(.modelUnavailable(.deviceNotEligible))
            CanonicalRowCase(
                rowNumber: 12,
                state: .paused(.modelUnavailable(.deviceNotEligible)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Mac Not Eligible for On-Device Model (deviceNotEligible)",
                expectedControls: [.selectModel],
                expectedControlLabels: ["Select Model…"]
            ),
            // 13. .paused(.modelUnavailable(.runtimeMissingOrInvalid))
            CanonicalRowCase(
                rowNumber: 13,
                state: .paused(.modelUnavailable(.runtimeMissingOrInvalid)),
                modality: .text,
                expectedPill: "Paused: Model Unavailable",
                expectedBannerTitle: "Selected Runtime Unavailable, Unsigned, or Uncontainable",
                expectedControls: [.recheckReadiness, .selectModel],
                expectedControlLabels: ["Re-check Readiness", "Select Model…"]
            ),
            // 14. .paused(.authRequired)
            CanonicalRowCase(
                rowNumber: 14,
                state: .paused(.authRequired),
                modality: .text,
                expectedPill: "Paused: Sign-In Required",
                expectedBannerTitle: "Authentication Required or Expired",
                expectedControls: [.signInOrUpdateKey, .selectModel],
                expectedControlLabels: ["Sign In / Update Key…", "Select Model…"]
            ),
            // 15. .paused(.quotaOrRateLimited)
            CanonicalRowCase(
                rowNumber: 15,
                state: .paused(.quotaOrRateLimited),
                modality: .text,
                expectedPill: "Paused: Limit Reached",
                expectedBannerTitle: "Rate or Plan Quota Limit Reached (Mic & Task Paused)",
                expectedControls: [.resume, .resumeTaskOnlyMuted, .selectModel],
                expectedControlLabels: ["Resume", "Resume Task Only (Muted)", "Select Model…"]
            ),
            // 16. .paused(.protectedAppBlocked(app))
            CanonicalRowCase(
                rowNumber: 16,
                state: .paused(.protectedAppBlocked(appName: "Mail")),
                modality: .text,
                expectedPill: "Paused: App Protected",
                expectedBannerTitle: "Control Blocked for Mail (System & App Protection Override)",
                expectedControls: [.openPrivacySettings, .resume, .stopInline],
                expectedControlLabels: ["Open Privacy Settings", "Resume", "Stop"]
            ),
            // 17. .paused(.permissionRevoked(perm))
            CanonicalRowCase(
                rowNumber: 17,
                state: .paused(.permissionRevoked(.accessibility)),
                modality: .text,
                expectedPill: "Paused: Permission Needed",
                expectedBannerTitle: "Accessibility Access Required",
                expectedControls: [.openPrivacySettings, .resume],
                expectedControlLabels: ["Open Privacy Settings", "Resume"]
            ),
            // 18. .paused(.networkError)
            CanonicalRowCase(
                rowNumber: 18,
                state: .paused(.networkError),
                modality: .text,
                expectedPill: "Paused: Network Error",
                expectedBannerTitle: "Connection Failed (No Fallback Performed)",
                expectedControls: [.resume, .selectModel],
                expectedControlLabels: ["Resume", "Select Model…"]
            ),
            // 19. .paused(.speechAssetMissing(loc))
            CanonicalRowCase(
                rowNumber: 19,
                state: .paused(.speechAssetMissing(localeIdentifier: "ja_JP")),
                modality: .text,
                expectedPill: "Paused: Speech Pack Needed",
                expectedBannerTitle: "On-Device Speech Pack Required (ja_JP)",
                expectedControls: [.installSpeechPack, .switchToTextCmdD],
                expectedControlLabels: ["Install Speech Pack", "Switch to Text (⌘D)"]
            ),
            // 20. .paused(.targetAmbiguousOrStalled)
            CanonicalRowCase(
                rowNumber: 20,
                state: .paused(.targetAmbiguousOrStalled),
                modality: .text,
                expectedPill: "Paused: Needs Guidance",
                expectedBannerTitle: "Target Ambiguous or Unchanged After Retry",
                expectedControls: [.resume, .selectModel, .stopInline],
                expectedControlLabels: ["Resume", "Select Model…", "Stop"]
            ),
            // 21. .stopped
            CanonicalRowCase(
                rowNumber: 21,
                state: .stopped,
                modality: .text,
                expectedPill: "Stopped",
                expectedBannerTitle: nil,
                expectedControls: [.composer, .modalityToggle(target: .voice), .modelSelector],
                expectedControlLabels: ["Composer", "Voice Mode (⌘D)", "Model"]
            )
        ]

        XCTAssertEqual(canonical21Rows.count, 21)

        for testCase in canonical21Rows {
            let resolved = SessionStatePresentation.resolve(
                for: testCase.state,
                modality: testCase.modality
            )
            XCTAssertEqual(
                resolved.hudPill,
                testCase.expectedPill,
                "Row \(testCase.rowNumber) HUD pill mismatch"
            )
            XCTAssertEqual(
                resolved.inlineBannerTitle,
                testCase.expectedBannerTitle,
                "Row \(testCase.rowNumber) banner title mismatch"
            )
            XCTAssertEqual(
                resolved.controls,
                testCase.expectedControls,
                "Row \(testCase.rowNumber) controls mismatch"
            )
            XCTAssertEqual(
                resolved.controlLabels,
                testCase.expectedControlLabels,
                "Row \(testCase.rowNumber) control labels mismatch"
            )
            XCTAssertFalse(resolved.isMotorHeld)
        }
    }

    func testModalityDependentControlsAcrossTextAndVoice() {
        let idleVoice = SessionStatePresentation.resolve(for: .idle, modality: .voice)
        XCTAssertEqual(idleVoice.hudPill, "Idle")
        XCTAssertNil(idleVoice.inlineBannerTitle)
        XCTAssertEqual(idleVoice.controlLabels, ["Composer", "Text Mode (⌘D)", "Model"])

        let thinkingText = SessionStatePresentation.resolve(for: .thinking, modality: .text)
        XCTAssertEqual(thinkingText.controls, [.stopPink])
        XCTAssertEqual(thinkingText.controlLabels, ["Stop"])
        XCTAssertTrue(InlineControlID.stopPink.usesPinkBorder)
        XCTAssertFalse(InlineControlID.stopInline.usesPinkBorder)

        let actingText = SessionStatePresentation.resolve(for: .acting, modality: .text)
        XCTAssertEqual(actingText.controls, [.stopPink])
        XCTAssertEqual(actingText.controlLabels, ["Stop"])

        let stoppedVoice = SessionStatePresentation.resolve(for: .stopped, modality: .voice)
        XCTAssertEqual(stoppedVoice.hudPill, "Stopped")
        XCTAssertNil(stoppedVoice.inlineBannerTitle)
        XCTAssertEqual(stoppedVoice.controls, [.composer, .unmuteMic, .modelSelector])
        XCTAssertEqual(stoppedVoice.controlLabels, ["Composer", "Unmute Mic", "Model"])
    }

    func testAllPermissionKindsInterpolateExactBannerTitles() {
        let expectedBanners: [(PermissionKind, String)] = [
            (.screenRecording, "Screen Recording Access Required"),
            (.accessibility, "Accessibility Access Required"),
            (.inputMonitoring, "Input Monitoring Access Required"),
            (.microphone, "Microphone Access Required")
        ]

        for (kind, expectedBanner) in expectedBanners {
            let presentation = SessionStatePresentation.resolve(
                for: .paused(.permissionRevoked(kind)),
                modality: .voice
            )
            XCTAssertEqual(presentation.hudPill, "Paused: Permission Needed")
            XCTAssertEqual(presentation.inlineBannerTitle, expectedBanner)
            XCTAssertEqual(presentation.controlLabels, ["Open Privacy Settings", "Resume"])
        }
    }

    func testComposerTypingMotorHoldPreservesActingPresentationWithoutTakeover() {
        let typing = ComposerTypingState(isFocused: true, hasMarkedText: true, hasActiveTyping: true)
        XCTAssertTrue(typing.holdsMotor)

        let actingHeld = SessionStatePresentation.resolve(
            for: .acting,
            modality: .text,
            composerTyping: typing
        )
        XCTAssertEqual(actingHeld.hudPill, "Acting")
        XCTAssertNil(actingHeld.inlineBannerTitle)
        XCTAssertEqual(actingHeld.controlLabels, ["Stop"])
        XCTAssertTrue(actingHeld.isMotorHeld)

        let idleWithFocus = SessionStatePresentation.resolve(
            for: .idle,
            modality: .text,
            composerTyping: typing
        )
        XCTAssertFalse(idleWithFocus.isMotorHeld)
    }

    func testProvenanceBadgeFormattedSentSummaryAndV2Contracts() throws {
        // Local Apple FM & verified-local 127.0.0.1 runtimes emit exact "0 bytes external".
        XCTAssertEqual(
            ProvenanceBadge.appleFoundationModelsDefault.formattedSentSummary,
            "0 bytes external"
        )
        let verifiedLocalOllama = ProvenanceBadge(
            brainLabel: "Ollama -> 127.0.0.1:11434",
            payerLabel: "Local Hardware",
            transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
            transmitsExternally: false,
            activeCustomRuleCount: 0
        )
        XCTAssertEqual(verifiedLocalOllama.formattedSentSummary, "0 bytes external")

        // External turn with 2 custom rules + ROI image matches DESIGN.md §5.5 example verbatim.
        let externalWithRulesAndROI = ProvenanceBadge(
            brainLabel: "OpenAI-Compatible -> api.example.com",
            payerLabel: "User API Key",
            transmittedModalities: [
                .systemPrompt,
                .customInstructions,
                .userTranscript,
                .axOcrCandidates,
                .stillImageROI
            ],
            transmitsExternally: true,
            activeCustomRuleCount: 2
        )
        XCTAssertEqual(
            externalWithRulesAndROI.formattedSentSummary,
            "Text + 2 Custom Rules + AX/OCR (+ROI Img)"
        )

        // External turn with 0 custom rules and no ROI image.
        let externalTextAndAX = ProvenanceBadge(
            brainLabel: "OpenAI-Compatible -> api.example.com",
            payerLabel: "User API Key",
            transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
            transmitsExternally: true,
            activeCustomRuleCount: 0
        )
        XCTAssertEqual(externalTextAndAX.formattedSentSummary, "Text + AX/OCR")

        // TurnInspectorEntry preserves activeCustomRules and roiImagePNG.
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47])
        let inspectorEntry = TurnInspectorEntry(
            turnID: UUID(),
            backendBrainLabel: "Apple FM -> This Mac",
            systemContractText: "System contract",
            activeCustomRules: ["Rule 1"],
            activeCustomRuleCount: 1,
            userTranscript: "Step 1 をクリック",
            candidateRowsSent: ["#e1 AXButton 'Step 1'"],
            imageAttached: true,
            roiImagePNG: pngBytes,
            imageDimsPx: CGSize(width: 512, height: 512),
            promptTokens: 312
        )
        XCTAssertEqual(inspectorEntry.activeCustomRules, ["Rule 1"])
        XCTAssertEqual(inspectorEntry.roiImagePNG, pngBytes)

        // Cross-origin redirect refusal maps to .networkError with status code preserved.
        let redirectError = ProviderError.crossOriginRedirectRefused(
            fromOrigin: "http://127.0.0.1:11434",
            toOrigin: "https://evil.example.com:443",
            statusCode: 303
        )
        XCTAssertEqual(redirectError.pauseReason, .networkError)

        // SavedModelSelection & KeychainPersistenceMode Codable round-trip.
        let endpointID = UUID()
        let selection = SavedModelSelection.configuredEndpoint(endpointID: endpointID)
        let decodedSelection = try JSONDecoder().decode(
            SavedModelSelection.self,
            from: try JSONEncoder().encode(selection)
        )
        XCTAssertEqual(decodedSelection, selection)

        let keychainFallback = KeychainPersistenceMode.sessionEphemeralFallback(
            reason: "errSecMissingEntitlement (-34018)"
        )
        let decodedKeychainMode = try JSONDecoder().decode(
            KeychainPersistenceMode.self,
            from: try JSONEncoder().encode(keychainFallback)
        )
        XCTAssertEqual(decodedKeychainMode, keychainFallback)
    }

    func testCoreValueContractsSpeedProfilesAbortTokenAndDecisionCoding() throws {
        XCTAssertEqual(ActionSpeedProfile.deliberate.easeDurationMs, 220)
        XCTAssertEqual(ActionSpeedProfile.deliberate.dwellDurationMs, 120)
        XCTAssertEqual(ActionSpeedProfile.deliberate.settleDurationMs, 250)
        XCTAssertEqual(ActionSpeedProfile.balanced.clickOffsetMs, 130)
        XCTAssertEqual(ActionSpeedProfile.balanced.totalStepDurationMs, 210)
        XCTAssertEqual(ActionSpeedProfile.fast.totalStepDurationMs, 52)

        XCTAssertLessThan(ConsequenceClass.none, .externalSend)
        XCTAssertLessThan(ConsequenceClass.externalSend, .publicPublish)
        XCTAssertLessThan(ConsequenceClass.publicPublish, .permanentDelete)

        let source = AbortEpochSource()
        let token = source.issueToken(isSessionActing: true)
        XCTAssertFalse(token.isAborted)
        XCTAssertTrue(token.isSessionActing)

        let callbackCount = OSAllocatedUnfairLock(initialState: 0)
        token.onAbort {
            callbackCount.withLock { $0 += 1 }
        }
        XCTAssertEqual(callbackCount.withLock { $0 }, 0)

        let bumpedEpoch = source.bumpEpoch()
        XCTAssertGreaterThan(bumpedEpoch, token.epoch)
        XCTAssertTrue(token.isAborted)
        XCTAssertEqual(callbackCount.withLock { $0 }, 1)
        XCTAssertThrowsError(try token.throwIfAborted())

        // Registering after abort fires immediately exactly once.
        token.onAbort {
            callbackCount.withLock { $0 += 1 }
        }
        XCTAssertEqual(callbackCount.withLock { $0 }, 2)

        // CanonicalOrigin keeps localhost and 127.0.0.1 distinct.
        let loopbackIP = CanonicalOrigin(urlString: "http://127.0.0.1:11434/v1")
        let localhostName = CanonicalOrigin(urlString: "http://localhost:11434/v1")
        XCTAssertNotNil(loopbackIP)
        XCTAssertNotNil(localhostName)
        XCTAssertNotEqual(loopbackIP, localhostName)
        XCTAssertEqual(CanonicalOrigin(urlString: "https://api.openai.com/v1")?.port, 443)

        // StepDecision JSON round-trip across flat ActionParameters, optional target, and CGRect? annotation.
        let decision = StepDecision(
            mode: .act,
            replyText: "Step 1 をクリックします。",
            annotations: [
                AnnotationSpec(
                    id: "a1",
                    shape: .circle,
                    targetCandidateID: "#e1",
                    normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
                )
            ],
            action: ActionSpec(
                target: .roiPoint(cropID: "roi_current", nx: 0.25, ny: 0.75),
                kind: .shortcut,
                parameters: ActionParameters(
                    keyCombo: "cmd+return",
                    bundleIdentifier: "com.apple.Notes"
                ),
                modelConsequenceHint: .none,
                expectedDelta: "Button pressed"
            )
        )
        let encoded = try JSONEncoder().encode(decision)
        let decoded = try JSONDecoder().decode(StepDecision.self, from: encoded)
        XCTAssertEqual(decoded, decision)

        // Targetless action (e.g. activateApp) round-trips with target == nil.
        let activateDecision = StepDecision(
            mode: .act,
            replyText: "Notes を前面に出します。",
            action: ActionSpec(
                target: nil,
                kind: .activateApp,
                parameters: ActionParameters(bundleIdentifier: "com.apple.Notes")
            )
        )
        let decodedActivate = try JSONDecoder().decode(
            StepDecision.self,
            from: try JSONEncoder().encode(activateDecision)
        )
        XCTAssertEqual(decodedActivate, activateDecision)
        XCTAssertNil(decodedActivate.action?.target)

        // MonotonicTime tick <-> nanosecond helpers are monotonic.
        let t0 = MonotonicTime.nowTicks()
        let sampleTicks: UInt64 = 24_000_000
        let ns = MonotonicTime.ticksToNanoseconds(sampleTicks)
        let backToTicks = MonotonicTime.nanosecondsToTicks(ns)
        let tickDiff = (backToTicks >= sampleTicks)
            ? (backToTicks - sampleTicks)
            : (sampleTicks - backToTicks)
        XCTAssertGreaterThan(t0, 0)
        XCTAssertGreaterThan(ns, 0)
        XCTAssertLessThanOrEqual(tickDiff, 2)
    }
}
