import ApplicationServices
import SkydiveCore
import SkydiveMotor
import XCTest

private struct StubProtectedAppProber: ProtectedAppProbing {
    let result: ProtectedAppProbeResult

    func probe(pid: Int32, bundleID: String?) -> ProtectedAppProbeResult {
        result
    }
}

final class ProtectedAppDetectorTests: XCTestCase {
    func testT8_27_3_InferredCrossAppBlockedOnMacOS27_3AndExactSection62Strings() {
        let blockingErrors: [AXError] = [.cannotComplete, .apiDisabled]
        for error in blockingErrors {
            let detector = ProtectedAppDetector(
                prober: StubProtectedAppProber(
                    result: ProtectedAppProbeResult(
                        isGlobalAccessibilityGranted: true,
                        axError: error,
                        isExplicitlyDeniedByAppProtection: false
                    )
                ),
                osVersionProvider: { MacOSVersion(major: 27, minor: 3, patch: 0) }
            )
            let result = detector.evaluate(
                context: ProtectedAppEvaluationContext(
                    targetPID: 200,
                    targetBundleID: "com.example.protectedb",
                    targetAppName: "ProtectedAppB",
                    lastSucceededPID: 100,
                    lastSucceededBundleID: "com.example.appa"
                )
            )
            XCTAssertTrue(result.isCrossAppTransition)
            XCTAssertEqual(result.classification, .inferredProtectionBlock)
            XCTAssertEqual(result.evaluatedOSVersion, .macOS27_3)
            XCTAssertEqual(result.pauseReason, .protectedAppBlocked(appName: "ProtectedAppB"))

            let presentation = SessionStatePresentation.resolve(
                for: .paused(result.pauseReason!),
                modality: .text
            )
            XCTAssertEqual(presentation.hudPill, "Paused: App Protected")
            XCTAssertEqual(
                presentation.inlineBannerTitle,
                "Control Blocked for ProtectedAppB (System & App Protection Override)"
            )
            XCTAssertEqual(presentation.controls, [.openPrivacySettings, .resume, .stopInline])
        }

        // Repeated cross-app zero-delta (>= threshold) on macOS 27.3+.
        let zeroDeltaDetector = ProtectedAppDetector(
            prober: StubProtectedAppProber(
                result: ProtectedAppProbeResult(
                    isGlobalAccessibilityGranted: true,
                    axError: .success
                )
            ),
            zeroDeltaCrossAppThreshold: 2,
            osVersionProvider: { .macOS27_3 }
        )
        let zeroDeltaResult = zeroDeltaDetector.evaluate(
            context: ProtectedAppEvaluationContext(
                targetPID: 200,
                targetBundleID: "com.example.protectedb",
                targetAppName: "ProtectedAppB",
                lastSucceededPID: 100,
                lastSucceededBundleID: "com.example.appa",
                consecutiveZeroDeltaCount: 2
            )
        )
        XCTAssertEqual(zeroDeltaResult.classification, .inferredProtectionBlock)
        XCTAssertEqual(zeroDeltaResult.pauseReason, .protectedAppBlocked(appName: "ProtectedAppB"))
        XCTAssertEqual(zeroDeltaResult.matchedSignal, "inferred_cross_app_zero_delta")

        // Observed blocking AXError returned during cross-app execution on macOS 27.3+.
        let observedErrorResult = zeroDeltaDetector.evaluate(
            context: ProtectedAppEvaluationContext(
                targetPID: 200,
                targetBundleID: "com.example.protectedb",
                targetAppName: "ProtectedAppB",
                lastSucceededPID: 100,
                lastSucceededBundleID: "com.example.appa",
                observedAXError: .cannotComplete
            )
        )
        XCTAssertEqual(observedErrorResult.classification, .inferredProtectionBlock)
        XCTAssertEqual(observedErrorResult.pauseReason, .protectedAppBlocked(appName: "ProtectedAppB"))
    }

    func testM5C_A1_ExplicitDenialOSGateSameAppAndNotImplementedExclusion() {
        // Explicit per-app denial triggers regardless of OS version or same-app context.
        let explicitPre273 = ProtectedAppDetector(
            prober: StubProtectedAppProber(
                result: ProtectedAppProbeResult(
                    isGlobalAccessibilityGranted: true,
                    axError: .success,
                    isExplicitlyDeniedByAppProtection: true
                )
            ),
            osVersionProvider: { MacOSVersion(major: 27, minor: 2, patch: 1) }
        )
        let explicitResult = explicitPre273.evaluate(
            context: ProtectedAppEvaluationContext(
                targetPID: 100,
                targetBundleID: "com.example.appa",
                targetAppName: "AppA",
                lastSucceededPID: 100,
                lastSucceededBundleID: "com.example.appa"
            )
        )
        XCTAssertEqual(explicitResult.classification, .explicitPerAppDenial)
        XCTAssertEqual(explicitResult.pauseReason, .protectedAppBlocked(appName: "AppA"))
        XCTAssertEqual(explicitResult.matchedSignal, "explicit_app_protection_denial")

        // Below macOS 27.3, inferred block signals MUST NOT trigger .protectedAppBlocked.
        for error: AXError in [.cannotComplete, .apiDisabled] {
            let pre273Detector = ProtectedAppDetector(
                prober: StubProtectedAppProber(
                    result: ProtectedAppProbeResult(isGlobalAccessibilityGranted: true, axError: error)
                ),
                osVersionProvider: { MacOSVersion(major: 27, minor: 2, patch: 1) }
            )
            let res = pre273Detector.evaluate(
                context: ProtectedAppEvaluationContext(
                    targetPID: 200,
                    targetBundleID: "com.example.protectedb",
                    targetAppName: "ProtectedAppB",
                    lastSucceededPID: 100,
                    lastSucceededBundleID: "com.example.appa",
                    consecutiveZeroDeltaCount: 5
                )
            )
            XCTAssertNil(res.pauseReason, "Expected no inferred pause on macOS 27.2.1 for \(error)")
            XCTAssertEqual(res.classification, .none)
        }

        // On macOS 27.3+, same-app transient .cannotComplete / .apiDisabled MUST NOT pause.
        for error: AXError in [.cannotComplete, .apiDisabled] {
            let sameAppDetector = ProtectedAppDetector(
                prober: StubProtectedAppProber(
                    result: ProtectedAppProbeResult(isGlobalAccessibilityGranted: true, axError: error)
                ),
                osVersionProvider: { .macOS27_3 }
            )
            let res = sameAppDetector.evaluate(
                context: ProtectedAppEvaluationContext(
                    targetPID: 100,
                    targetBundleID: "com.example.appa",
                    targetAppName: "AppA",
                    lastSucceededPID: 100,
                    lastSucceededBundleID: "com.example.appa"
                )
            )
            XCTAssertFalse(res.isCrossAppTransition)
            XCTAssertNil(res.pauseReason)
            XCTAssertEqual(res.classification, .none)
        }

        // On macOS 27.3+ cross-app, .notImplemented alone MUST NOT trigger inferred block.
        let notImplementedDetector = ProtectedAppDetector(
            prober: StubProtectedAppProber(
                result: ProtectedAppProbeResult(isGlobalAccessibilityGranted: true, axError: .notImplemented)
            ),
            osVersionProvider: { .macOS27_3 }
        )
        let notImplRes = notImplementedDetector.evaluate(
            context: ProtectedAppEvaluationContext(
                targetPID: 200,
                targetBundleID: "com.example.appb",
                targetAppName: "AppB",
                lastSucceededPID: 100,
                lastSucceededBundleID: "com.example.appa",
                observedAXError: .notImplemented
            )
        )
        XCTAssertTrue(notImplRes.isCrossAppTransition)
        XCTAssertNil(notImplRes.pauseReason)
        XCTAssertEqual(notImplRes.classification, .none)
        XCTAssertFalse(ProtectedAppDetector.isInferredBlockingAXError(.notImplemented))
        XCTAssertFalse(ProtectedAppDetector.isPerAppBlockingAXError(.notImplemented))
    }

    func testGlobalAccessibilityRevocationIsNotMisclassifiedAsProtectedApp() {
        let cases: [(AXError, Bool)] = [(.apiDisabled, false), (.cannotComplete, false), (.success, true)]
        for (error, explicitDenied) in cases {
            let detector = ProtectedAppDetector(
                prober: StubProtectedAppProber(
                    result: ProtectedAppProbeResult(
                        isGlobalAccessibilityGranted: false,
                        axError: error,
                        isExplicitlyDeniedByAppProtection: explicitDenied
                    )
                ),
                osVersionProvider: { .macOS27_3 }
            )
            let result = detector.evaluate(
                context: ProtectedAppEvaluationContext(
                    targetPID: 200,
                    targetBundleID: "com.example.protectedb",
                    targetAppName: "ProtectedAppB",
                    lastSucceededPID: 100,
                    lastSucceededBundleID: "com.example.appa",
                    consecutiveZeroDeltaCount: 5
                )
            )
            XCTAssertEqual(result.pauseReason, .permissionRevoked(.accessibility))
            XCTAssertEqual(result.classification, .globalAccessibilityRevoked)
            let presentation = SessionStatePresentation.resolve(
                for: .paused(result.pauseReason!),
                modality: .text
            )
            XCTAssertEqual(presentation.hudPill, "Paused: Permission Needed")
            XCTAssertEqual(presentation.inlineBannerTitle, "Accessibility Access Required")
        }
    }

    func testUnprotectedAppAndSameAppZeroDeltaDoNotTriggerPause() {
        let successDetector = ProtectedAppDetector(
            prober: StubProtectedAppProber(
                result: ProtectedAppProbeResult(isGlobalAccessibilityGranted: true, axError: .success)
            ),
            osVersionProvider: { .macOS27_3 }
        )
        let benignCrossApp = successDetector.evaluate(
            context: ProtectedAppEvaluationContext(
                targetPID: 200,
                targetBundleID: "com.example.appb",
                targetAppName: "AppB",
                lastSucceededPID: 100,
                lastSucceededBundleID: "com.example.appa",
                consecutiveZeroDeltaCount: 1
            )
        )
        XCTAssertNil(benignCrossApp.pauseReason)
        XCTAssertEqual(benignCrossApp.classification, .none)
        XCTAssertTrue(benignCrossApp.isCrossAppTransition)

        let noValueDetector = ProtectedAppDetector(
            prober: StubProtectedAppProber(
                result: ProtectedAppProbeResult(isGlobalAccessibilityGranted: true, axError: .noValue)
            ),
            osVersionProvider: { .macOS27_3 }
        )
        let sameAppZeroDelta = noValueDetector.evaluate(
            context: ProtectedAppEvaluationContext(
                targetPID: 100,
                targetBundleID: "com.example.appa",
                targetAppName: "AppA",
                lastSucceededPID: 100,
                lastSucceededBundleID: "com.example.appa",
                consecutiveZeroDeltaCount: 5
            )
        )
        XCTAssertNil(sameAppZeroDelta.pauseReason)
        XCTAssertEqual(sameAppZeroDelta.classification, .none)
        XCTAssertFalse(sameAppZeroDelta.isCrossAppTransition)
    }
}
