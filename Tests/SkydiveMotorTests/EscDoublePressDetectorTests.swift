import SkydiveCore
import SkydiveMotor
import XCTest

final class EscDoublePressDetectorTests: XCTestCase {
    private func ticks(addingMilliseconds ms: UInt64, to base: UInt64) -> UInt64 {
        base + MonotonicTime.nanosecondsToTicks(ms * 1_000_000)
    }

    func testSingleEscapeArms1000msWindowWithoutStopping() {
        var detector = EscDoublePressDetector()
        let t0: UInt64 = 1_000_000

        XCTAssertTrue(EscDoublePressDetector.isEscapeKeyCode(0x35))
        XCTAssertFalse(EscDoublePressDetector.isEscapeKeyCode(0x00))
        XCTAssertFalse(detector.isArmed(atContinuousTicks: t0))

        let first = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t0,
            isActing: true
        )
        XCTAssertEqual(first, .armedFirstPress(didExpirePreviousWindow: false))
        XCTAssertTrue(detector.isArmed(atContinuousTicks: t0))
        XCTAssertTrue(detector.isArmed(atContinuousTicks: ticks(addingMilliseconds: 400, to: t0)))
        XCTAssertTrue(detector.isArmed(atContinuousTicks: ticks(addingMilliseconds: 1_000, to: t0)))
    }

    func testSecondEscapeWithin1000msTriggersStopAndDisarms() {
        var detector = EscDoublePressDetector()
        let t0: UInt64 = 5_000_000

        _ = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t0,
            isActing: true
        )

        // T4c canonical 400 ms second press.
        let t400 = ticks(addingMilliseconds: 400, to: t0)
        let second = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t400,
            isActing: true
        )

        guard case .triggeredSecondPressStop(let elapsedNs) = second else {
            XCTFail("Expected second Esc at 400 ms to trigger stop, got \(second)")
            return
        }
        XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 400.0, accuracy: 0.5)
        XCTAssertFalse(detector.isArmed(atContinuousTicks: t400))

        // Exact 1,000 ms inclusive upper bound also triggers stop.
        let t2000 = ticks(addingMilliseconds: 2_000, to: t0)
        _ = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t2000,
            isActing: true
        )
        let t3000 = ticks(addingMilliseconds: 1_000, to: t2000)
        let boundaryOutcome = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t3000,
            isActing: true
        )
        if case .triggeredSecondPressStop = boundaryOutcome {
            // Expected inclusive <= 1,000 ms stop.
        } else {
            XCTFail("Expected Esc #2 at exact 1,000 ms boundary to trigger stop, got \(boundaryOutcome)")
        }
    }

    func testWindowBeyond1000msDisarmsAndRearmsFreshOnSubsequentPress() {
        var detector = EscDoublePressDetector()
        let t0: UInt64 = 10_000_000

        _ = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t0,
            isActing: true
        )

        let t1001 = ticks(addingMilliseconds: 1_001, to: t0)
        XCTAssertFalse(detector.isArmed(atContinuousTicks: t1001))
        XCTAssertTrue(detector.disarmIfExpired(atContinuousTicks: t1001))
        XCTAssertNil(detector.armedAtContinuousTicks)

        // Also test automatic expiry -> rearm transition when disarmIfExpired wasn't polled explicitly.
        let t2000 = ticks(addingMilliseconds: 2_000, to: t0)
        _ = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t2000,
            isActing: true
        )

        let t3200 = ticks(addingMilliseconds: 1_200, to: t2000)
        let lateSecond = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t3200,
            isActing: true
        )
        XCTAssertEqual(lateSecond, .armedFirstPress(didExpirePreviousWindow: true))
        XCTAssertTrue(detector.isArmed(atContinuousTicks: t3200))

        // Pressing again 300 ms after the re-armed press triggers stop.
        let t3500 = ticks(addingMilliseconds: 300, to: t3200)
        let third = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t3500,
            isActing: true
        )
        if case .triggeredSecondPressStop = third {
            XCTAssertFalse(detector.isArmed(atContinuousTicks: t3500))
        } else {
            XCTFail("Expected second press within new 1,000 ms window to trigger stop, got \(third)")
        }
    }

    func testKeyUpAndKeyAutorepeatAreConsumedWithoutTriggeringOrDisarming() {
        var detector = EscDoublePressDetector()
        let t0: UInt64 = 20_000_000

        _ = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t0,
            isActing: true
        )

        let keyUpOutcome = detector.evaluateEscapeEvent(
            isKeyDown: false,
            isAutorepeat: false,
            atContinuousTicks: ticks(addingMilliseconds: 40, to: t0),
            isActing: true
        )
        XCTAssertEqual(keyUpOutcome, .consumedNonTriggerEvent)
        XCTAssertTrue(detector.isArmed(atContinuousTicks: ticks(addingMilliseconds: 40, to: t0)))

        let repeatOutcome = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: true,
            atContinuousTicks: ticks(addingMilliseconds: 200, to: t0),
            isActing: true
        )
        XCTAssertEqual(repeatOutcome, .consumedNonTriggerEvent)
        XCTAssertTrue(detector.isArmed(atContinuousTicks: ticks(addingMilliseconds: 200, to: t0)))

        let realSecondDown = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: ticks(addingMilliseconds: 400, to: t0),
            isActing: true
        )
        if case .triggeredSecondPressStop = realSecondDown {
            // Pass.
        } else {
            XCTFail("Expected genuine second keyDown to trigger stop after keyUp/autorepeat, got \(realSecondDown)")
        }
    }

    func testEscapeWhileNotActingIsIgnoredAndClearsArmedState() {
        var detector = EscDoublePressDetector()
        let t0: UInt64 = 30_000_000

        _ = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: t0,
            isActing: true
        )
        XCTAssertTrue(detector.isArmed(atContinuousTicks: t0))

        let notActing = detector.evaluateEscapeEvent(
            isKeyDown: true,
            isAutorepeat: false,
            atContinuousTicks: ticks(addingMilliseconds: 100, to: t0),
            isActing: false
        )
        XCTAssertEqual(notActing, .ignoredNotActing)
        XCTAssertFalse(detector.isArmed(atContinuousTicks: ticks(addingMilliseconds: 100, to: t0)))
    }
}
