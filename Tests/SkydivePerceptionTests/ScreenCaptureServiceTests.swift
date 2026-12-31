import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SkydiveCore
@testable import SkydivePerception
import XCTest
import os

// MARK: - Deterministic Clock & Mock ScreenCapture Backend Driver

private final class SimulatedCaptureClock: PerceptionClock, Sendable {
    private let nsLock: OSAllocatedUnfairLock<UInt64>

    init(initialNanoseconds: UInt64 = 10_000_000_000) {
        self.nsLock = OSAllocatedUnfairLock(initialState: initialNanoseconds)
    }

    func nowTicks() -> UInt64 {
        MonotonicTime.nanosecondsToTicks(nowNanoseconds())
    }

    func nowNanoseconds() -> UInt64 {
        nsLock.withLock { $0 }
    }

    func advance(nanoseconds deltaNs: UInt64) {
        nsLock.withLock { $0 &+= deltaNs }
    }
}

private final class MockScreenCaptureDriver: ScreenCaptureBackendDriving, Sendable {
    struct State: Sendable {
        var permissionGranted: Bool = true
        var startStreamCallCount: Int = 0
        var stopStreamCallCount: Int = 0
        var updateExcludedCallCount: Int = 0
        var captureStillCallCount: Int = 0
        var lastQueueDepth: Int?
        var lastFramesPerSecond: Int?
        var lastExcludedWindowIDs: Set<UInt32> = []
        var lastCurrentProcessPID: Int32?
        var lastPixelScaleOverride: Double?
        var activeFrameCallback: (@Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void)?
        var nextStillBitmap: CapturedBitmapFrame?
        var scriptedStillOutcomes: [Result<CapturedBitmapFrame, ScreenCaptureError>] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(permissionGranted: Bool = true, nextStillBitmap: CapturedBitmapFrame? = nil) {
        var initial = State()
        initial.permissionGranted = permissionGranted
        initial.nextStillBitmap = nextStillBitmap
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func snapshot() -> State {
        state.withLock { $0 }
    }

    func setPermissionGranted(_ granted: Bool) {
        state.withLock { $0.permissionGranted = granted }
    }

    func configureScriptedStillOutcomes(
        _ outcomes: [Result<CapturedBitmapFrame, ScreenCaptureError>],
        resetCallCount: Bool = true
    ) {
        state.withLock { mutable in
            mutable.scriptedStillOutcomes = outcomes
            if resetCallCount {
                mutable.captureStillCallCount = 0
            }
        }
    }

    func emitStreamLuma(_ grid: LumaGrid64x36, metadata: CapturedFrameMetadata) {
        let callback = state.withLock { $0.activeFrameCallback }
        callback?(grid, metadata)
    }

    // MARK: - ScreenCaptureBackendDriving

    func checkScreenRecordingPermission() -> Bool {
        state.withLock { $0.permissionGranted }
    }

    func startDisplayStream(
        queueDepth: Int,
        framesPerSecond: Int,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
    ) async throws {
        try state.withLock { mutable in
            guard mutable.permissionGranted else {
                throw ScreenCaptureError.permissionDenied
            }
            mutable.startStreamCallCount += 1
            mutable.lastQueueDepth = queueDepth
            mutable.lastFramesPerSecond = framesPerSecond
            mutable.lastExcludedWindowIDs = excludedWindowIDs
            mutable.lastCurrentProcessPID = currentProcessPID
            mutable.activeFrameCallback = onCompleteFrameLuma
        }
    }

    func updateStreamExcludedWindows(_ excludedWindowIDs: Set<UInt32>, currentProcessPID: Int32) async {
        state.withLock { mutable in
            mutable.updateExcludedCallCount += 1
            mutable.lastExcludedWindowIDs = excludedWindowIDs
            mutable.lastCurrentProcessPID = currentProcessPID
        }
    }

    func stopDisplayStream() async {
        state.withLock { mutable in
            mutable.stopStreamCallCount += 1
            mutable.activeFrameCallback = nil
        }
    }

    func captureStillImage(
        targetWindowID: UInt32?,
        targetDisplayID: UInt32?,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        pixelScaleOverride: Double?
    ) async throws -> CapturedBitmapFrame {
        try state.withLock { mutable in
            guard mutable.permissionGranted else {
                throw ScreenCaptureError.permissionDenied
            }
            mutable.captureStillCallCount += 1
            mutable.lastExcludedWindowIDs = excludedWindowIDs
            mutable.lastCurrentProcessPID = currentProcessPID
            mutable.lastPixelScaleOverride = pixelScaleOverride
            if !mutable.scriptedStillOutcomes.isEmpty {
                let scripted = mutable.scriptedStillOutcomes.removeFirst()
                let frame = try scripted.get()
                var updatedMeta = frame.metadata
                updatedMeta.excludedWindowIDs = excludedWindowIDs
                if let scale = pixelScaleOverride {
                    updatedMeta.backingScaleFactor = scale
                }
                return CapturedBitmapFrame(cgImage: frame.cgImage, metadata: updatedMeta)
            }
            guard let frame = mutable.nextStillBitmap else {
                throw ScreenCaptureError.captureFailed("No mock bitmap configured")
            }
            var updatedMeta = frame.metadata
            updatedMeta.excludedWindowIDs = excludedWindowIDs
            if let scale = pixelScaleOverride {
                updatedMeta.backingScaleFactor = scale
            }
            return CapturedBitmapFrame(cgImage: frame.cgImage, metadata: updatedMeta)
        }
    }
}

// MARK: - ScreenCaptureServiceTests

final class ScreenCaptureServiceTests: XCTestCase {
    func testQueueDepthClampedToThreeThroughEightRange() async {
        XCTAssertEqual(ScreenCaptureService.defaultQueueDepth, 3)
        XCTAssertEqual(ScreenCaptureService.minClampedQueueDepth, 3)
        XCTAssertEqual(ScreenCaptureService.maxClampedQueueDepth, 8)

        let clampCases: [(requested: Int, expected: Int)] = [
            (-10, 3),
            (0, 3),
            (1, 3),
            (2, 3),
            (3, 3),
            (5, 5),
            (8, 8),
            (9, 8),
            (64, 8)
        ]

        for testCase in clampCases {
            let driver = MockScreenCaptureDriver()
            let service = ScreenCaptureService(
                queueDepth: testCase.requested,
                driver: driver
            )
            let configuredDepth = await service.queueDepth
            XCTAssertEqual(
                configuredDepth,
                testCase.expected,
                "Requested queueDepth \(testCase.requested) must clamp to \(testCase.expected)"
            )

            await service.setSamplingMode(.activeTwoFPS)
            let driverSnapshot = driver.snapshot()
            XCTAssertEqual(driverSnapshot.lastQueueDepth, testCase.expected)
            XCTAssertEqual(driverSnapshot.lastFramesPerSecond, 2)
        }
    }

    func testSamplingModeZeroFPSWhenIdleMutedStoppedOrPausedAndTwoFPSWhenActive() async {
        let driver = MockScreenCaptureDriver(permissionGranted: true)
        let service = ScreenCaptureService(driver: driver)

        let initialMode = await service.currentSamplingMode()
        XCTAssertEqual(initialMode, .inactiveZeroFPS)
        XCTAssertEqual(driver.snapshot().startStreamCallCount, 0)

        // Active states -> 2 fps stream.
        let activeStates: [SessionState] = [.listening, .thinking, .acting]
        for state in activeStates {
            await service.updateForSessionState(state)
            let mode = await service.currentSamplingMode()
            XCTAssertEqual(mode, .activeTwoFPS, "Expected 2 fps in state \(state)")
        }
        // Stream starts once and stays running across .listening -> .thinking -> .acting.
        XCTAssertEqual(driver.snapshot().startStreamCallCount, 1)
        XCTAssertEqual(driver.snapshot().stopStreamCallCount, 0)

        // Inactive & resource-hygiene paused states -> 0 fps (SCStream stopped).
        let zeroFPSStates: [SessionState] = [
            .idle,
            .muted,
            .stopped,
            .awaitingApproval,
            .paused(.manualTakeover),
            .paused(.visionUnsupported),
            .paused(.modelChanged),
            .paused(.targetAmbiguousOrStalled),
            .paused(.permissionRevoked(.screenRecording))
        ]

        for state in zeroFPSStates {
            await service.setSamplingMode(.activeTwoFPS)
            let runningMode = await service.currentSamplingMode()
            XCTAssertEqual(runningMode, .activeTwoFPS)

            await service.updateForSessionState(state)
            let haltedMode = await service.currentSamplingMode()
            XCTAssertEqual(haltedMode, .inactiveZeroFPS, "Expected 0 fps in state \(state)")
        }
        XCTAssertGreaterThanOrEqual(driver.snapshot().stopStreamCallCount, zeroFPSStates.count)

        // TCC-safe fail-closed check: denied Screen Recording never starts SCStream or captures stills.
        let deniedDriver = MockScreenCaptureDriver(permissionGranted: false)
        let deniedService = ScreenCaptureService(driver: deniedDriver)
        await deniedService.setSamplingMode(.activeTwoFPS)
        let deniedMode = await deniedService.currentSamplingMode()
        XCTAssertEqual(deniedMode, .inactiveZeroFPS)
        XCTAssertEqual(deniedDriver.snapshot().startStreamCallCount, 0)

        let deniedROI = await deniedService.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1024),
            preferredWindowID: 101,
            preferredWindowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 520, height: 312),
            cropID: "roi_current",
            pixelScaleOverride: nil
        )
        XCTAssertNil(deniedROI)
        XCTAssertEqual(deniedDriver.snapshot().captureStillCallCount, 0)
    }

    func testDisplayFilterExcludesAllOverlayDismissAndHUDWindowIDs() async throws {
        let skydivePID: Int32 = 9001
        let targetAppPID: Int32 = 4242

        // ExcludedWindowBox tracks HUD (701), Settings (702), Onboarding (703),
        // per-screen SkydiveOverlayWindows (801, 802), and 24x24 SkydiveOverlayDismissPanels (811..815).
        let boxWindowIDs: Set<UInt32> = [701, 702, 703, 801, 802, 811, 812, 813, 814, 815]
        let excludedBox = ExcludedWindowBox(initialWindowIDs: boxWindowIDs)

        let displays = [
            ShareableDisplayDescriptor(
                displayID: 1,
                frameQuartzPt: CGRect(x: 0, y: 0, width: 1512, height: 982),
                backingScaleFactor: 2.0
            )
        ]

        // Include an extra Skydive-owned transient window (799) discovered via `owningPID == skydivePID`.
        let baseWindows = [
            ShareableWindowDescriptor(
                windowID: 701,
                owningPID: skydivePID,
                frameQuartzPt: CGRect(x: 400, y: 24, width: 712, height: 148),
                windowLayer: 26
            ),
            ShareableWindowDescriptor(
                windowID: 799,
                owningPID: skydivePID,
                frameQuartzPt: CGRect(x: 0, y: 0, width: 1512, height: 982),
                windowLayer: 25
            ),
            ShareableWindowDescriptor(
                windowID: 300,
                owningPID: targetAppPID,
                frameQuartzPt: CGRect(x: 120, y: 100, width: 520, height: 276),
                windowLayer: 0
            )
        ]

        let expectedExcluded = boxWindowIDs.union([799])

        // 1. Display filter planning excludes every Skydive window ID.
        let displayPlan = try XCTUnwrap(
            ScreenCaptureFilterPlanner.planStillCapture(
                displays: displays,
                windows: baseWindows,
                targetWindowID: nil,
                targetDisplayID: 1,
                explicitExcludedWindowIDs: excludedBox.read(),
                currentProcessPID: skydivePID,
                pixelScaleOverride: nil
            )
        )
        XCTAssertEqual(
            displayPlan,
            .displayExcludingWindows(
                displayID: 1,
                excludedWindowIDs: expectedExcluded,
                contentRectQuartzPt: CGRect(x: 0, y: 0, width: 1512, height: 982),
                pixelWidth: 3024,
                pixelHeight: 1964,
                effectiveScale: 2.0
            )
        )

        // 2. Single-window filter planning without overflowing popups uses desktopIndependentWindow
        //    and respects `pixelScaleOverride` (1.0 -> 520x276 px vs default 2.0 -> 1040x552 px).
        let window1xPlan = try XCTUnwrap(
            ScreenCaptureFilterPlanner.planStillCapture(
                displays: displays,
                windows: baseWindows,
                targetWindowID: 300,
                targetDisplayID: 1,
                explicitExcludedWindowIDs: excludedBox.read(),
                currentProcessPID: skydivePID,
                pixelScaleOverride: 1.0
            )
        )
        XCTAssertEqual(
            window1xPlan,
            .desktopIndependentWindow(
                windowID: 300,
                displayID: 1,
                excludedWindowIDs: expectedExcluded,
                contentRectQuartzPt: CGRect(x: 120, y: 100, width: 520, height: 276),
                pixelWidth: 520,
                pixelHeight: 276,
                effectiveScale: 1.0
            )
        )

        // 3. When an open menu/popover owned by targetAppPID extends outside window 300,
        //    falls back to display capture excluding all Skydive windows so the menu is visible.
        var windowsWithOverflowMenu = baseWindows
        windowsWithOverflowMenu.append(
            ShareableWindowDescriptor(
                windowID: 301,
                owningPID: targetAppPID,
                frameQuartzPt: CGRect(x: 560, y: 200, width: 220, height: 260),
                windowLayer: 101
            )
        )
        let overflowPlan = try XCTUnwrap(
            ScreenCaptureFilterPlanner.planStillCapture(
                displays: displays,
                windows: windowsWithOverflowMenu,
                targetWindowID: 300,
                targetDisplayID: 1,
                explicitExcludedWindowIDs: excludedBox.read(),
                currentProcessPID: skydivePID,
                pixelScaleOverride: nil
            )
        )
        if case .displayExcludingWindows(let dispID, let excluded, _, _, _, _) = overflowPlan {
            XCTAssertEqual(dispID, 1)
            XCTAssertEqual(excluded, expectedExcluded)
        } else {
            XCTFail("Expected displayExcludingWindows fallback when target app menu overflows window bounds")
        }

        // 4. Verify ScreenCaptureService forwards ExcludedWindowBox IDs on stream start, dynamic update, and still capture.
        let sampleImage = try Self.makeSolidBGRAImage(widthPx: 520, heightPx: 276, gray: 96)
        let sampleFrame = CapturedBitmapFrame(
            cgImage: sampleImage,
            metadata: CapturedFrameMetadata(
                frameSequence: 1,
                displayID: 1,
                windowID: 300,
                capturedAtContinuousTicks: 1_000,
                pixelWidth: 520,
                pixelHeight: 276,
                backingScaleFactor: 1.0,
                contentRectQuartzPt: CGRect(x: 120, y: 100, width: 520, height: 276)
            )
        )
        let driver = MockScreenCaptureDriver(permissionGranted: true, nextStillBitmap: sampleFrame)
        let service = ScreenCaptureService(
            excludedWindowBox: excludedBox,
            driver: driver,
            currentProcessPID: skydivePID
        )

        await service.setSamplingMode(.activeTwoFPS)
        XCTAssertEqual(driver.snapshot().lastExcludedWindowIDs, boxWindowIDs)
        XCTAssertEqual(driver.snapshot().lastCurrentProcessPID, skydivePID)

        // Add a newly materialized child dismiss panel (816) and sync.
        excludedBox.insert(816)
        await service.syncExcludedWindows()
        XCTAssertEqual(driver.snapshot().updateExcludedCallCount, 1)
        XCTAssertTrue(driver.snapshot().lastExcludedWindowIDs.contains(816))

        let roiCandidate = await service.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1024),
            preferredWindowID: 300,
            preferredWindowBoundsQuartzPt: CGRect(x: 120, y: 100, width: 520, height: 276),
            cropID: "roi_current",
            pixelScaleOverride: 1.0
        )
        let capturedROI = try XCTUnwrap(roiCandidate)
        XCTAssertEqual(driver.snapshot().lastPixelScaleOverride, 1.0)
        XCTAssertTrue(capturedROI.metadata.excludedWindowIDs.isSuperset(of: boxWindowIDs.union([816])))
    }

    func testDropsIncompleteAndStaleBuffersAndRetainsOnlyLumaGridNotFullResCGImage() async throws {
        let clock = SimulatedCaptureClock(initialNanoseconds: 20_000_000_000)
        let displayBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let emittedLock = OSAllocatedUnfairLock<[(LumaGrid64x36, CapturedFrameMetadata)]>(initialState: [])

        let processor = ScreenCaptureStreamSampleProcessor(
            displayID: 1,
            backingScaleFactor: 2.0,
            contentRectQuartzPt: displayBounds,
            excludedWindowIDs: [801, 811],
            clock: clock
        ) { grid, meta in
            emittedLock.withLock { $0.append((grid, meta)) }
        }

        // 1. Incomplete SCFrameStatus values (.idle, .blank, .suspended, .started, .stopped) and missing status -> dropped.
        let incompleteStatuses: [SCFrameStatus?] = [.idle, .blank, .suspended, .started, .stopped, nil]
        for (idx, badStatus) in incompleteStatuses.enumerated() {
            let sample = try Self.makeSyntheticSampleBuffer(
                widthPx: 128,
                heightPx: 72,
                grayValue: 180,
                ptsSeconds: Double(idx + 1) * 0.5,
                status: badStatus
            )
            let accepted = processor.processSampleBuffer(
                sample,
                outputType: .screen,
                receivedAtContinuousTicks: clock.nowTicks(),
                capturedAtContinuousTicksOverride: clock.nowTicks()
            )
            XCTAssertFalse(accepted, "Buffer with status \(String(describing: badStatus)) must be dropped")
        }
        XCTAssertTrue(emittedLock.withLock { $0.isEmpty })

        // 2. Stale .complete buffer (> 750 ms old: 820 ms) -> dropped.
        let nowTicks1 = clock.nowTicks()
        let staleTicks = MonotonicTime.nanosecondsToTicks(clock.nowNanoseconds() - 820_000_000)
        let staleSample = try Self.makeSyntheticSampleBuffer(
            widthPx: 128,
            heightPx: 72,
            grayValue: 200,
            ptsSeconds: 10.0,
            status: .complete
        )
        XCTAssertFalse(
            processor.processSampleBuffer(
                staleSample,
                outputType: .screen,
                receivedAtContinuousTicks: nowTicks1,
                capturedAtContinuousTicksOverride: staleTicks
            )
        )
        XCTAssertTrue(emittedLock.withLock { $0.isEmpty })

        // 3. Fresh .complete buffer (100 ms old <= 750 ms) -> accepted, extracts exact LumaGrid64x36.
        let freshCaptureTicks = MonotonicTime.nanosecondsToTicks(clock.nowNanoseconds() - 100_000_000)
        let freshSample = try Self.makeSyntheticSampleBuffer(
            widthPx: 128,
            heightPx: 72,
            grayValue: 128,
            ptsSeconds: 11.0,
            status: .complete
        )
        XCTAssertTrue(
            processor.processSampleBuffer(
                freshSample,
                outputType: .screen,
                receivedAtContinuousTicks: nowTicks1,
                capturedAtContinuousTicksOverride: freshCaptureTicks
            )
        )
        let emittedAfterFresh = emittedLock.withLock { $0 }
        XCTAssertEqual(emittedAfterFresh.count, 1)
        XCTAssertEqual(emittedAfterFresh[0].0.cellMeans.count, LumaGrid64x36.cellCount)
        XCTAssertTrue(emittedAfterFresh[0].0.cellMeans.allSatisfy { $0 == 128 })

        // 4. Non-monotonic / duplicate timestamp buffer -> dropped.
        clock.advance(nanoseconds: 50_000_000)
        let duplicateTicksSample = try Self.makeSyntheticSampleBuffer(
            widthPx: 128,
            heightPx: 72,
            grayValue: 240,
            ptsSeconds: 10.9,
            status: .complete
        )
        XCTAssertFalse(
            processor.processSampleBuffer(
                duplicateTicksSample,
                outputType: .screen,
                receivedAtContinuousTicks: clock.nowTicks(),
                capturedAtContinuousTicksOverride: freshCaptureTicks
            )
        )
        XCTAssertEqual(emittedLock.withLock { $0.count }, 1)

        // 5. Verify ScreenCaptureService actor level also drops stale/non-monotonic callbacks
        //    and retains ONLY LumaGrid64x36 (zero CGImage fields anywhere on ScreenCaptureService).
        let driver = MockScreenCaptureDriver(permissionGranted: true)
        let service = ScreenCaptureService(driver: driver, clock: clock)
        await service.setSamplingMode(.activeTwoFPS)

        let validGrid = emittedAfterFresh[0].0
        let validMeta = CapturedFrameMetadata(
            frameSequence: 1,
            displayID: 1,
            capturedAtContinuousTicks: clock.nowTicks(),
            pixelWidth: 3024,
            pixelHeight: 1964,
            backingScaleFactor: 2.0,
            contentRectQuartzPt: displayBounds,
            excludedWindowIDs: [801]
        )
        driver.emitStreamLuma(validGrid, metadata: validMeta)

        // Wait briefly for the actor ingestion Task to run.
        for _ in 0..<20 {
            if await service.latestStreamLumaGrid() != nil {
                break
            }
            await Task.yield()
        }
        let retainedCandidate = await service.latestStreamLumaGrid()
        let retainedGrid = try XCTUnwrap(retainedCandidate)
        XCTAssertEqual(retainedGrid, validGrid)

        // Emit a > 750 ms stale grid into ScreenCaptureService -> ignored, validGrid preserved.
        clock.advance(nanoseconds: 900_000_000)
        let staleGrid = LumaGrid64x36(
            cellMeans: [UInt8](repeating: 15, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: displayBounds,
            computedAtContinuousTicks: validMeta.capturedAtContinuousTicks
        )
        var staleMeta = validMeta
        staleMeta.frameSequence = 2
        staleMeta.capturedAtContinuousTicks = MonotonicTime.nanosecondsToTicks(clock.nowNanoseconds() - 800_000_000)
        driver.emitStreamLuma(staleGrid, metadata: staleMeta)
        await Task.yield()
        let stillValidGrid = await service.latestStreamLumaGrid()
        XCTAssertEqual(stillValidGrid, validGrid)

        // Runtime reflection audit: ScreenCaptureService holds zero CGImage or CVPixelBuffer properties.
        let mirror = Mirror(reflecting: service)
        for child in mirror.children {
            let valueType = type(of: child.value)
            XCTAssertFalse(
                valueType == CGImage.self || valueType == Optional<CGImage>.self,
                "ScreenCaptureService property \(child.label ?? "?") must not retain a CGImage"
            )
            let typeDescription = String(describing: valueType)
            XCTAssertFalse(
                typeDescription.contains("CGImage")
                    || typeDescription.contains("CVBuffer")
                    || typeDescription.contains("CVPixelBuffer")
                    || typeDescription.contains("CMSampleBuffer"),
                "ScreenCaptureService property \(child.label ?? "?") has prohibited pixel buffer type \(typeDescription)"
            )
        }
    }

    func testTransientStillCaptureSingleRetryRecoversOnceCapsAtOneRetryAndNeverRetriesPermissionDenied() async throws {
        let defaultService = ScreenCaptureService(driver: MockScreenCaptureDriver())
        let defaultRetryDelay = await defaultService.transientStillCaptureRetryDelay
        XCTAssertEqual(defaultRetryDelay, .milliseconds(30))

        let windowBounds = CGRect(x: 120, y: 100, width: 520, height: 276)
        let sampleImage = try Self.makeSolidBGRAImage(widthPx: 520, heightPx: 276, gray: 144)
        let sampleFrame = CapturedBitmapFrame(
            cgImage: sampleImage,
            metadata: CapturedFrameMetadata(
                frameSequence: 7,
                displayID: 1,
                windowID: 300,
                capturedAtContinuousTicks: 5_000,
                pixelWidth: 520,
                pixelHeight: 276,
                backingScaleFactor: 1.0,
                contentRectQuartzPt: windowBounds
            )
        )

        let driver = MockScreenCaptureDriver(permissionGranted: true)
        let service = ScreenCaptureService(
            driver: driver,
            transientStillCaptureRetryDelay: .zero
        )
        let configuredDelay = await service.transientStillCaptureRetryDelay
        XCTAssertEqual(configuredDelay, .zero)

        // (a) Transient ScreenCaptureError.captureFailed on attempt 1 recovers on attempt 2 (captureStillCallCount == 2, non-nil frame).
        driver.configureScriptedStillOutcomes([
            .failure(.captureFailed("Transient window mutation error")),
            .success(sampleFrame)
        ])
        let recovered = await service.captureRawStillBitmap(
            preferredWindowID: 300,
            preferredWindowBoundsQuartzPt: windowBounds,
            pixelScaleOverride: 1.0
        )
        XCTAssertEqual(driver.snapshot().captureStillCallCount, 2)
        let unwrappedRecovered = try XCTUnwrap(recovered)
        XCTAssertEqual(unwrappedRecovered.frame.metadata.windowID, 300)
        XCTAssertEqual(unwrappedRecovered.frame.cgImage.width, 520)
        XCTAssertEqual(unwrappedRecovered.frame.cgImage.height, 276)
        XCTAssertEqual(unwrappedRecovered.lumaGrid.cellMeans.count, LumaGrid64x36.cellCount)

        // (b) Persistent failure caps at 1 retry (captureStillCallCount == 2, returns nil).
        driver.configureScriptedStillOutcomes([
            .failure(.captureFailed("Attempt 1 failed")),
            .failure(.captureFailed("Attempt 2 failed")),
            .success(sampleFrame)
        ])
        let persistentFailure = await service.captureRawStillBitmap(
            preferredWindowID: 300,
            preferredWindowBoundsQuartzPt: windowBounds,
            pixelScaleOverride: 1.0
        )
        XCTAssertNil(persistentFailure)
        XCTAssertEqual(driver.snapshot().captureStillCallCount, 2)

        // (c.1) ScreenCaptureError.permissionDenied thrown by captureStillImage performs 0 retries (captureStillCallCount == 1, returns nil).
        driver.configureScriptedStillOutcomes([
            .failure(.permissionDenied),
            .success(sampleFrame)
        ])
        let thrownPermissionDenied = await service.captureRawStillBitmap(
            preferredWindowID: 300,
            preferredWindowBoundsQuartzPt: windowBounds,
            pixelScaleOverride: 1.0
        )
        XCTAssertNil(thrownPermissionDenied)
        XCTAssertEqual(driver.snapshot().captureStillCallCount, 1)

        // (c.2) Denied permission on preflight performs 0 attempts (captureStillCallCount == 0, returns nil).
        driver.setPermissionGranted(false)
        driver.configureScriptedStillOutcomes([.success(sampleFrame)])
        let preflightPermissionDenied = await service.captureRawStillBitmap(
            preferredWindowID: 300,
            preferredWindowBoundsQuartzPt: windowBounds,
            pixelScaleOverride: 1.0
        )
        XCTAssertNil(preflightPermissionDenied)
        XCTAssertEqual(driver.snapshot().captureStillCallCount, 0)
    }

    func testR12B6StaleDisplayStreamStartNeverStopsNewerActiveDisplayStream() async throws {
        final class AsyncTestGate: Sendable {
            private struct State: Sendable {
                var entered = false
                var released = false
                var enterWaiters: [CheckedContinuation<Bool, Never>] = []
                var releaseWaiters: [CheckedContinuation<Void, Never>] = []
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())

            func enterAndWait() async {
                let shouldWait = lock.withLock { state -> Bool in
                    state.entered = true
                    let waiters = state.enterWaiters
                    state.enterWaiters.removeAll()
                    for w in waiters { w.resume(returning: true) }
                    return !state.released
                }
                guard shouldWait else { return }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let resumeNow = lock.withLock { state -> Bool in
                        if state.released { return true }
                        state.releaseWaiters.append(cont)
                        return false
                    }
                    if resumeNow { cont.resume() }
                }
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if lock.withLock({ $0.entered }) { return true }
                return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    let alreadyEntered = lock.withLock { state -> Bool in
                        if state.entered { return true }
                        state.enterWaiters.append(cont)
                        return false
                    }
                    if alreadyEntered {
                        cont.resume(returning: true)
                        return
                    }
                    Task.detached { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard let self else { return }
                        let timedOut = self.lock.withLock { state -> [CheckedContinuation<Bool, Never>] in
                            let pending = state.enterWaiters
                            state.enterWaiters.removeAll()
                            return pending
                        }
                        for w in timedOut { w.resume(returning: false) }
                    }
                }
            }

            func release() {
                let waiters = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.released = true
                    let pending = state.releaseWaiters
                    state.releaseWaiters.removeAll()
                    return pending
                }
                for w in waiters { w.resume() }
            }
        }

        // Tokenized per-start driver mirroring ScreenCaptureKitDriver's streamGeneration ownership.
        final class TokenizedGatedScreenCaptureDriver: ScreenCaptureBackendDriving, Sendable {
            struct StreamToken: Equatable, Sendable {
                let id: UInt64
            }
            struct State: Sendable {
                var streamGeneration: UInt64 = 0
                var activeStreamToken: StreamToken?
                var startedTokens: [StreamToken] = []
                var stoppedTokens: [StreamToken] = []
                var startHookQueue: [@Sendable (StreamToken) async throws -> Void] = []
            }

            private let state = OSAllocatedUnfairLock(initialState: State())

            func enqueueStartHook(_ hook: @escaping @Sendable (StreamToken) async throws -> Void) {
                state.withLock { $0.startHookQueue.append(hook) }
            }

            func snapshot() -> (active: StreamToken?, started: [StreamToken], stopped: [StreamToken]) {
                state.withLock { ($0.activeStreamToken, $0.startedTokens, $0.stoppedTokens) }
            }

            func checkScreenRecordingPermission() -> Bool { true }

            func startDisplayStream(
                queueDepth: Int,
                framesPerSecond: Int,
                excludedWindowIDs: Set<UInt32>,
                currentProcessPID: Int32,
                onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
            ) async throws {
                let (token, prior, hook) = state.withLock { current -> (StreamToken, StreamToken?, (@Sendable (StreamToken) async throws -> Void)?) in
                    current.streamGeneration &+= 1
                    let tok = StreamToken(id: current.streamGeneration)
                    let prev = current.activeStreamToken
                    current.activeStreamToken = nil
                    current.startedTokens.append(tok)
                    let nextHook = current.startHookQueue.isEmpty ? nil : current.startHookQueue.removeFirst()
                    return (tok, prev, nextHook)
                }
                if let prior {
                    state.withLock { $0.stoppedTokens.append(prior) }
                }
                if let hook {
                    try await hook(token)
                }
                let toStop = state.withLock { current -> StreamToken? in
                    guard current.streamGeneration == token.id else {
                        // Stale start: stop ONLY this stale token; never touch current.activeStreamToken.
                        return token
                    }
                    let superseded = current.activeStreamToken
                    current.activeStreamToken = token
                    return superseded
                }
                if let toStop {
                    state.withLock { $0.stoppedTokens.append(toStop) }
                }
            }

            func updateStreamExcludedWindows(_ excludedWindowIDs: Set<UInt32>, currentProcessPID: Int32) async {}

            func stopDisplayStream() async {
                let active = state.withLock { current -> StreamToken? in
                    current.streamGeneration &+= 1
                    let tok = current.activeStreamToken
                    current.activeStreamToken = nil
                    return tok
                }
                if let active {
                    state.withLock { $0.stoppedTokens.append(active) }
                }
            }

            func captureStillImage(
                targetWindowID: UInt32?,
                targetDisplayID: UInt32?,
                excludedWindowIDs: Set<UInt32>,
                currentProcessPID: Int32,
                pixelScaleOverride: Double?
            ) async throws -> CapturedBitmapFrame {
                throw ScreenCaptureError.captureFailed("Unused in R12-B6 test")
            }
        }

        // Case 1: Start A pauses -> Stop (.inactiveZeroFPS) -> Restart B succeeds -> Start A resumes.
        // Only A's stale stream is stopped; B stays active and service.currentSamplingMode() == .activeTwoFPS.
        do {
            let driver = TokenizedGatedScreenCaptureDriver()
            let service = ScreenCaptureService(driver: driver)
            let startAGate = AsyncTestGate()
            driver.enqueueStartHook { _ in
                await startAGate.enterAndWait()
            }

            let startATask = Task {
                await service.setSamplingMode(.activeTwoFPS)
            }
            let enteredA = await startAGate.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(enteredA)

            await service.setSamplingMode(.inactiveZeroFPS)
            let stoppedMode = await service.currentSamplingMode()
            XCTAssertEqual(stoppedMode, .inactiveZeroFPS)

            await service.setSamplingMode(.activeTwoFPS)
            let restartedMode = await service.currentSamplingMode()
            XCTAssertEqual(restartedMode, .activeTwoFPS)
            let midSnap = driver.snapshot()
            XCTAssertEqual(midSnap.started.count, 2)
            let tokenA = midSnap.started[0]
            let tokenB = midSnap.started[1]
            XCTAssertEqual(midSnap.active, tokenB)

            // Release stale Start A: must stop ONLY A, never B, and must leave mode at .activeTwoFPS.
            startAGate.release()
            await startATask.value

            let finalMode = await service.currentSamplingMode()
            let finalSnap = driver.snapshot()
            XCTAssertEqual(finalMode, .activeTwoFPS)
            XCTAssertEqual(finalSnap.active, tokenB, "Stream B must remain active when stale Start A finishes")
            XCTAssertEqual(finalSnap.stopped, [tokenA], "ONLY stale stream A must be stopped")
        }

        // Case 2: Stale Start C throws after Restart D succeeded -> must NOT overwrite .activeTwoFPS.
        do {
            let driver = TokenizedGatedScreenCaptureDriver()
            let service = ScreenCaptureService(driver: driver)
            let startCGate = AsyncTestGate()
            driver.enqueueStartHook { _ in
                await startCGate.enterAndWait()
                throw ScreenCaptureError.captureFailed("stale start failure")
            }

            let startCTask = Task {
                await service.setSamplingMode(.activeTwoFPS)
            }
            let enteredC = await startCGate.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(enteredC)

            await service.setSamplingMode(.inactiveZeroFPS)
            await service.setSamplingMode(.activeTwoFPS)
            let modeAfterD = await service.currentSamplingMode()
            XCTAssertEqual(modeAfterD, .activeTwoFPS)
            let tokenD = try XCTUnwrap(driver.snapshot().active)

            startCGate.release()
            await startCTask.value

            let finalMode = await service.currentSamplingMode()
            let finalSnap = driver.snapshot()
            XCTAssertEqual(finalMode, .activeTwoFPS, "Stale throwing Start C must not overwrite mode set by Restart D")
            XCTAssertEqual(finalSnap.active, tokenD)
        }
    }

    func testR13B5PermissionRevokedDuringInFlightStartInvalidatesAndStopsStream() async throws {
        final class PermissionRevokingGatedDriver: ScreenCaptureBackendDriving, Sendable {
            struct State: Sendable {
                var permissionGranted: Bool = true
                var streamGeneration: UInt64 = 0
                var activeToken: UInt64?
                var startedTokens: [UInt64] = []
                var stoppedTokens: [UInt64] = []
                var stopCallCount: Int = 0
                var lastCallback: (@Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void)?
                var gate: AsyncStreamGate?
            }

            final class AsyncStreamGate: Sendable {
                private struct GateState: Sendable {
                    var entered = false
                    var released = false
                    var enterWaiters: [CheckedContinuation<Bool, Never>] = []
                    var releaseWaiters: [CheckedContinuation<Void, Never>] = []
                }
                private let lock = OSAllocatedUnfairLock(initialState: GateState())
                func enterAndWait() async {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let (enterWaiters, alreadyReleased) = lock.withLock { s -> ([CheckedContinuation<Bool, Never>], Bool) in
                            s.entered = true
                            let ew = s.enterWaiters
                            s.enterWaiters.removeAll()
                            if s.released { return (ew, true) }
                            s.releaseWaiters.append(cont)
                            return (ew, false)
                        }
                        for w in enterWaiters { w.resume(returning: true) }
                        if alreadyReleased { cont.resume() }
                    }
                }
                func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                    if lock.withLock({ $0.entered }) { return true }
                    return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        let already = lock.withLock { s -> Bool in
                            if s.entered { return true }
                            s.enterWaiters.append(cont)
                            return false
                        }
                        if already { cont.resume(returning: true); return }
                        Task.detached { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard let self else { return }
                            let timedOut = self.lock.withLock { s -> [CheckedContinuation<Bool, Never>] in
                                let pending = s.enterWaiters
                                s.enterWaiters.removeAll()
                                return pending
                            }
                            for w in timedOut { w.resume(returning: false) }
                        }
                    }
                }
                func release() {
                    let waiters = lock.withLock { s -> [CheckedContinuation<Void, Never>] in
                        s.released = true
                        let pending = s.releaseWaiters
                        s.releaseWaiters.removeAll()
                        return pending
                    }
                    for w in waiters { w.resume() }
                }
            }

            private let state = OSAllocatedUnfairLock(initialState: State())

            func setPermissionGranted(_ granted: Bool) {
                state.withLock { $0.permissionGranted = granted }
            }
            func setGate(_ gate: AsyncStreamGate?) {
                state.withLock { $0.gate = gate }
            }
            func snapshot() -> (active: UInt64?, started: [UInt64], stopped: [UInt64], stopCalls: Int) {
                state.withLock { ($0.activeToken, $0.startedTokens, $0.stoppedTokens, $0.stopCallCount) }
            }
            func emitStaleFrame(_ luma: LumaGrid64x36, metadata: CapturedFrameMetadata) {
                state.withLock { $0.lastCallback }?(luma, metadata)
            }

            func checkScreenRecordingPermission() -> Bool {
                state.withLock { $0.permissionGranted }
            }

            func startDisplayStream(
                queueDepth: Int,
                framesPerSecond: Int,
                excludedWindowIDs: Set<UInt32>,
                currentProcessPID: Int32,
                onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
            ) async throws {
                let (token, gate) = state.withLock { s -> (UInt64, AsyncStreamGate?) in
                    s.streamGeneration &+= 1
                    let tok = s.streamGeneration
                    s.startedTokens.append(tok)
                    s.lastCallback = onCompleteFrameLuma
                    let g = s.gate
                    s.gate = nil
                    return (tok, g)
                }
                if let gate {
                    await gate.enterAndWait()
                }
                let toStop = state.withLock { s -> UInt64? in
                    guard s.streamGeneration == token else { return token }
                    let prior = s.activeToken
                    s.activeToken = token
                    return prior
                }
                if let toStop {
                    state.withLock { $0.stoppedTokens.append(toStop) }
                }
            }

            func updateStreamExcludedWindows(_ excludedWindowIDs: Set<UInt32>, currentProcessPID: Int32) async {}

            func stopDisplayStream() async {
                let active = state.withLock { s -> UInt64? in
                    s.streamGeneration &+= 1
                    s.stopCallCount += 1
                    let existing = s.activeToken
                    s.activeToken = nil
                    return existing
                }
                if let active {
                    state.withLock { $0.stoppedTokens.append(active) }
                }
            }

            func captureStillImage(
                targetWindowID: UInt32?,
                targetDisplayID: UInt32?,
                excludedWindowIDs: Set<UInt32>,
                currentProcessPID: Int32,
                pixelScaleOverride: Double?
            ) async throws -> CapturedBitmapFrame {
                throw ScreenCaptureError.permissionDenied
            }
        }

        let clock = SimulatedCaptureClock(initialNanoseconds: 20_000_000_000)
        let driver = PermissionRevokingGatedDriver()
        let service = ScreenCaptureService(driver: driver, clock: clock)
        let gate = PermissionRevokingGatedDriver.AsyncStreamGate()
        driver.setGate(gate)

        let startTask = Task {
            await service.setSamplingMode(.activeTwoFPS)
        }
        let entered = await gate.waitUntilEntered(timeout: .seconds(2))
        XCTAssertTrue(entered)

        // Revoke permission while Start 1 is in flight and request .activeTwoFPS again.
        driver.setPermissionGranted(false)
        await service.setSamplingMode(.activeTwoFPS)
        let modeDuringRevoke = await service.currentSamplingMode()
        XCTAssertEqual(modeDuringRevoke, .inactiveZeroFPS)
        XCTAssertGreaterThanOrEqual(driver.snapshot().stopCalls, 1)

        // Release Start 1: stale stream must be stopped and frame callbacks ignored.
        gate.release()
        await startTask.value

        let finalMode = await service.currentSamplingMode()
        let finalSnap = driver.snapshot()
        XCTAssertEqual(finalMode, .inactiveZeroFPS)
        XCTAssertNil(finalSnap.active)
        XCTAssertEqual(finalSnap.stopped, [1])

        let ticks = clock.nowTicks()
        let staleGrid = LumaGrid64x36(
            cellMeans: Array(repeating: 99, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: CGRect(x: 0, y: 0, width: 1280, height: 720),
            computedAtContinuousTicks: ticks
        )
        let staleMeta = CapturedFrameMetadata(
            frameSequence: 1,
            displayID: 1,
            capturedAtContinuousTicks: ticks,
            pixelWidth: 1280,
            pixelHeight: 720,
            backingScaleFactor: 2.0,
            contentRectQuartzPt: CGRect(x: 0, y: 0, width: 1280, height: 720)
        )
        driver.emitStaleFrame(staleGrid, metadata: staleMeta)
        for _ in 0..<20 {
            await Task.yield()
        }
        let latest = await service.latestStreamLumaGrid()
        XCTAssertNil(latest, "Revoked/stale stream callback must never populate latestStreamLumaGrid")
    }

    func testR13A3StaleStreamFrameCallbackCannotOverwriteNewerStreamLuma() async throws {
        final class MultiCallbackDriver: ScreenCaptureBackendDriving, Sendable {
            struct State: Sendable {
                var callbacks: [(@Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void)] = []
                var startCount: Int = 0
                var updateExcludedCount: Int = 0
            }
            private let state = OSAllocatedUnfairLock(initialState: State())

            func callback(at index: Int) -> (@Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void)? {
                state.withLock { $0.callbacks.indices.contains(index) ? $0.callbacks[index] : nil }
            }
            func counts() -> (starts: Int, updates: Int) {
                state.withLock { ($0.startCount, $0.updateExcludedCount) }
            }

            func checkScreenRecordingPermission() -> Bool { true }
            func startDisplayStream(
                queueDepth: Int,
                framesPerSecond: Int,
                excludedWindowIDs: Set<UInt32>,
                currentProcessPID: Int32,
                onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
            ) async throws {
                state.withLock {
                    $0.startCount += 1
                    $0.callbacks.append(onCompleteFrameLuma)
                }
            }
            func updateStreamExcludedWindows(_ excludedWindowIDs: Set<UInt32>, currentProcessPID: Int32) async {
                state.withLock { $0.updateExcludedCount += 1 }
            }
            func stopDisplayStream() async {}
            func captureStillImage(
                targetWindowID: UInt32?,
                targetDisplayID: UInt32?,
                excludedWindowIDs: Set<UInt32>,
                currentProcessPID: Int32,
                pixelScaleOverride: Double?
            ) async throws -> CapturedBitmapFrame {
                throw ScreenCaptureError.captureFailed("Unused in R13-A3 test")
            }
        }

        let clock = SimulatedCaptureClock(initialNanoseconds: 30_000_000_000)
        let driver = MultiCallbackDriver()
        let service = ScreenCaptureService(driver: driver, clock: clock)

        await service.setSamplingMode(.activeTwoFPS)
        await service.setSamplingMode(.inactiveZeroFPS)
        await service.setSamplingMode(.activeTwoFPS)
        let cb1 = try XCTUnwrap(driver.callback(at: 0))
        let cb2 = try XCTUnwrap(driver.callback(at: 1))
        XCTAssertEqual(driver.counts().starts, 2)

        func makeFrame(gray: UInt8, seq: UInt64, ticks: UInt64) -> (LumaGrid64x36, CapturedFrameMetadata) {
            let bounds = CGRect(x: 0, y: 0, width: 1280, height: 720)
            let grid = LumaGrid64x36(
                cellMeans: Array(repeating: gray, count: LumaGrid64x36.cellCount),
                sourceBoundsQuartzPt: bounds,
                computedAtContinuousTicks: ticks
            )
            let meta = CapturedFrameMetadata(
                frameSequence: seq,
                displayID: 1,
                capturedAtContinuousTicks: ticks,
                pixelWidth: 1280,
                pixelHeight: 720,
                backingScaleFactor: 2.0,
                contentRectQuartzPt: bounds
            )
            return (grid, meta)
        }

        // Stream 2 frame at t1 (gray 200) is accepted.
        let t1 = clock.nowTicks()
        let frame2A = makeFrame(gray: 200, seq: 1, ticks: t1)
        cb2(frame2A.0, frame2A.1)
        var accepted2A = false
        for _ in 0..<200 {
            if await service.latestStreamLumaGrid()?.cellMeans.first == 200 {
                accepted2A = true
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(accepted2A)

        // Stale Stream 1 callback with newer timestamp t2 > t1 (gray 42) must be rejected.
        clock.advance(nanoseconds: 100_000_000)
        let t2 = clock.nowTicks()
        let stale1 = makeFrame(gray: 42, seq: 9, ticks: t2)
        let targetCount = await service.processedStreamCallbackCountForTesting() + 1
        cb1(stale1.0, stale1.1)
        var processedStale = false
        for _ in 0..<200 {
            if await service.processedStreamCallbackCountForTesting() >= targetCount {
                processedStale = true
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(processedStale, "Expected stale Stream 1 callback to finish processing")
        let gridAfterStale = await service.latestStreamLumaGrid()
        let metaAfterStale = await service.latestStreamFrameMetadata()
        XCTAssertEqual(gridAfterStale?.cellMeans.first, 200, "Stale Stream 1 callback must not overwrite Stream 2 luma")
        XCTAssertEqual(metaAfterStale?.capturedAtContinuousTicks, t1)

        // Excluded-window refresh fast path keeps accepting frames from active Stream 2 without restarting.
        await service.setSamplingMode(.activeTwoFPS)
        XCTAssertEqual(driver.counts().starts, 2, "Excluded-window refresh must not start a new stream")
        XCTAssertGreaterThanOrEqual(driver.counts().updates, 1)

        clock.advance(nanoseconds: 100_000_000)
        let t3 = clock.nowTicks()
        let frame2B = makeFrame(gray: 123, seq: 2, ticks: t3)
        cb2(frame2B.0, frame2B.1)
        var accepted2B = false
        for _ in 0..<200 {
            if await service.latestStreamLumaGrid()?.cellMeans.first == 123 {
                accepted2B = true
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(accepted2B, "Active Stream 2 must keep accepting frames after excluded-window refresh")
    }

    // MARK: - Helpers

    private static func makeSolidBGRAImage(widthPx: Int, heightPx: Int, gray: UInt8) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        )
        if let raw = ctx.data {
            let ptr = raw.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(widthPx * heightPx) {
                ptr[i * 4 + 0] = gray
                ptr[i * 4 + 1] = gray
                ptr[i * 4 + 2] = gray
                ptr[i * 4 + 3] = 255
            }
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    private static func makeSyntheticSampleBuffer(
        widthPx: Int,
        heightPx: Int,
        grayValue: UInt8,
        ptsSeconds: Double,
        status: SCFrameStatus?
    ) throws -> CMSampleBuffer {
        var pixelBufferOpt: CVPixelBuffer?
        let cvStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            widthPx,
            heightPx,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBufferOpt
        )
        XCTAssertEqual(cvStatus, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pixelBufferOpt)

        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixelBuffer, []), kCVReturnSuccess)
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<heightPx {
                let row = ptr + y * bytesPerRow
                for x in 0..<widthPx {
                    row[x * 4 + 0] = grayValue
                    row[x * 4 + 1] = grayValue
                    row[x * 4 + 2] = grayValue
                    row[x * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var formatDescOpt: CMVideoFormatDescription?
        XCTAssertEqual(
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &formatDescOpt
            ),
            noErr
        )
        let formatDesc = try XCTUnwrap(formatDescOpt)

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: CMTime(seconds: ptsSeconds, preferredTimescale: 1_000),
            decodeTimeStamp: .invalid
        )

        var sampleBufferOpt: CMSampleBuffer?
        XCTAssertEqual(
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescription: formatDesc,
                sampleTiming: &timing,
                sampleBufferOut: &sampleBufferOpt
            ),
            noErr
        )
        let sampleBuffer = try XCTUnwrap(sampleBufferOpt)

        if let status,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let nsArray = attachments as NSArray
            if nsArray.count > 0, let dict = nsArray.object(at: 0) as? NSMutableDictionary {
                dict.setObject(NSNumber(value: status.rawValue), forKey: SCStreamFrameInfo.status.rawValue as NSString)
            }
        }

        return sampleBuffer
    }
}
