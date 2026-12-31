import CoreGraphics
import Foundation
import SkydiveCore
import SkydivePerception
import XCTest
import os

// MARK: - Pipeline Test Doubles

private final class PipelinePerceptionClock: PerceptionClock, Sendable {
    func nowTicks() -> UInt64 { 50_000 }
    func nowNanoseconds() -> UInt64 { 50_000_000 }
}

private final class StaticAXDriver: AXSnapshotTestDriving, Sendable {
    private let windowsList: [AXOnScreenWindowDescriptor]
    private let rootSnapshot: AXSimulatedRootSnapshot
    private let nodesMap: [String: AXSimulatedNodeSnapshot]
    private let timedOutNodeIDsByAttempt: [Int: Set<String>]
    private let copyRootsState: OSAllocatedUnfairLock<(callCount: Int, pendingFailures: [AXIPCError])>

    init(
        windowBounds: CGRect = CGRect(x: 100, y: 80, width: 800, height: 600),
        buttonTitles: [String],
        initialCopyRootsFailures: [AXIPCError] = [],
        timedOutNodeIDsByAttempt: [Int: Set<String>] = [:]
    ) {
        self.windowsList = [
            AXOnScreenWindowDescriptor(
                windowID: 201,
                ownerPID: 5555,
                layer: 0,
                boundsQuartzPt: windowBounds,
                title: "Target Window"
            )
        ]

        let childIDs = buttonTitles.indices.map { "btn-\($0)" }
        var builtNodes: [String: AXSimulatedNodeSnapshot] = [
            "win-1": AXSimulatedNodeSnapshot(
                role: "AXWindow",
                title: "Target Window",
                screenRectPt: windowBounds,
                windowNumber: 201,
                children: childIDs
            )
        ]
        for (idx, title) in buttonTitles.enumerated() {
            builtNodes["btn-\(idx)"] = AXSimulatedNodeSnapshot(
                role: "AXButton",
                title: title,
                screenRectPt: CGRect(
                    x: windowBounds.minX + 20,
                    y: windowBounds.minY + CGFloat(40 + idx * 34),
                    width: 160,
                    height: 28
                )
            )
        }
        self.rootSnapshot = AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"])
        self.nodesMap = builtNodes
        self.timedOutNodeIDsByAttempt = timedOutNodeIDsByAttempt
        self.copyRootsState = OSAllocatedUnfairLock(
            initialState: (callCount: 0, pendingFailures: initialCopyRootsFailures)
        )
    }

    func copyRootsCallCount() -> Int {
        copyRootsState.withLock { $0.callCount }
    }

    func currentProcessID() -> Int32 { 9999 }

    func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor? {
        AXFrontmostApplicationDescriptor(
            pid: 5555,
            bundleID: "app.skydive.fixture",
            localizedName: "Fixture"
        )
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] { windowsList }

    func createApplicationElement(pid: Int32) -> String? { "app-\(pid)" }

    func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        .success(())
    }

    func copyRoots(appNodeID: String, pid: Int32, timeoutSeconds: Float) -> Result<AXSimulatedRootSnapshot, AXIPCError> {
        let scriptedFailure: AXIPCError? = copyRootsState.withLock { state in
            state.callCount += 1
            if !state.pendingFailures.isEmpty {
                return state.pendingFailures.removeFirst()
            }
            return nil
        }
        if let scriptedFailure {
            return .failure(scriptedFailure)
        }
        return .success(rootSnapshot)
    }

    func inspectNode(nodeID: String, timeoutSeconds: Float) -> Result<AXSimulatedNodeSnapshot, AXIPCError> {
        let currentAttempt = copyRootsState.withLock { $0.callCount }
        if timedOutNodeIDsByAttempt[currentAttempt]?.contains(nodeID) == true {
            return .failure(.ipcTimeout)
        }
        guard let snap = nodesMap[nodeID] else {
            return .failure(.invalidElement)
        }
        return .success(snap)
    }

    func copyLiveRectAndWindow(nodeID: String, timeoutSeconds: Float) -> Result<AXLiveRectAndWindow, AXIPCError> {
        guard let snap = nodesMap[nodeID], let rect = snap.screenRectPt else {
            return .failure(.invalidElement)
        }
        return .success(AXLiveRectAndWindow(screenRectPt: rect, windowNumber: snap.windowNumber))
    }

    func performPress(nodeID: String, timeoutSeconds: Float) -> Bool { true }
    func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool { true }
    func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool { true }
}

private final class MutableVerificationAXDriver: AXSnapshotTestDriving, Sendable {
    struct State: Sendable {
        var windowID: UInt32
        var windowBounds: CGRect
        var buttonTitles: [String]
        var forceTimeoutOnButton0: Bool = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        windowID: UInt32 = 201,
        windowBounds: CGRect = CGRect(x: 100, y: 80, width: 800, height: 600),
        buttonTitles: [String]
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                windowID: windowID,
                windowBounds: windowBounds,
                buttonTitles: buttonTitles
            )
        )
    }

    func update(_ mutate: @Sendable (inout State) -> Void) {
        state.withLock { mutate(&$0) }
    }

    func currentProcessID() -> Int32 { 9999 }

    func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor? {
        AXFrontmostApplicationDescriptor(
            pid: 5555,
            bundleID: "app.skydive.fixture",
            localizedName: "Fixture"
        )
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] {
        let current = state.withLock { $0 }
        return [
            AXOnScreenWindowDescriptor(
                windowID: current.windowID,
                ownerPID: 5555,
                layer: 0,
                boundsQuartzPt: current.windowBounds,
                title: "Window \(current.windowID)"
            )
        ]
    }

    func createApplicationElement(pid: Int32) -> String? { "app-\(pid)" }

    func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        .success(())
    }

    func copyRoots(appNodeID: String, pid: Int32, timeoutSeconds: Float) -> Result<AXSimulatedRootSnapshot, AXIPCError> {
        .success(AXSimulatedRootSnapshot(focusedWindow: "win-active", windows: ["win-active"]))
    }

    func inspectNode(nodeID: String, timeoutSeconds: Float) -> Result<AXSimulatedNodeSnapshot, AXIPCError> {
        let current = state.withLock { $0 }
        if nodeID == "win-active" {
            let childIDs = current.buttonTitles.indices.map { "btn-\($0)" }
            return .success(
                AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Window \(current.windowID)",
                    screenRectPt: current.windowBounds,
                    windowNumber: current.windowID,
                    children: childIDs
                )
            )
        }
        if nodeID == "btn-0", current.forceTimeoutOnButton0 {
            return .failure(.ipcTimeout)
        }
        guard nodeID.hasPrefix("btn-"),
              let idx = Int(nodeID.dropFirst(4)),
              current.buttonTitles.indices.contains(idx) else {
            return .failure(.invalidElement)
        }
        return .success(
            AXSimulatedNodeSnapshot(
                role: "AXButton",
                title: current.buttonTitles[idx],
                screenRectPt: CGRect(
                    x: current.windowBounds.minX + 20,
                    y: current.windowBounds.minY + CGFloat(40 + idx * 34),
                    width: 160,
                    height: 28
                ),
                windowNumber: current.windowID
            )
        )
    }

    func copyLiveRectAndWindow(nodeID: String, timeoutSeconds: Float) -> Result<AXLiveRectAndWindow, AXIPCError> {
        switch inspectNode(nodeID: nodeID, timeoutSeconds: timeoutSeconds) {
        case .failure(let err):
            return .failure(err)
        case .success(let snap):
            guard let rect = snap.screenRectPt else {
                return .failure(.invalidElement)
            }
            return .success(AXLiveRectAndWindow(screenRectPt: rect, windowNumber: snap.windowNumber))
        }
    }

    func performPress(nodeID: String, timeoutSeconds: Float) -> Bool { true }
    func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool { true }
    func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool { true }
}

private final class PipelineScreenDriver: ScreenCaptureBackendDriving, Sendable {
    private let lock: OSAllocatedUnfairLock<(permission: Bool, captureCount: Int, frame: CapturedBitmapFrame)>

    init(permissionGranted: Bool = true, frame: CapturedBitmapFrame) {
        self.lock = OSAllocatedUnfairLock(
            initialState: (permission: permissionGranted, captureCount: 0, frame: frame)
        )
    }

    func captureCount() -> Int {
        lock.withLock { $0.captureCount }
    }

    func checkScreenRecordingPermission() -> Bool {
        lock.withLock { $0.permission }
    }

    func startDisplayStream(
        queueDepth: Int,
        framesPerSecond: Int,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
    ) async throws {}

    func updateStreamExcludedWindows(_ excludedWindowIDs: Set<UInt32>, currentProcessPID: Int32) async {}
    func stopDisplayStream() async {}

    func captureStillImage(
        targetWindowID: UInt32?,
        targetDisplayID: UInt32?,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        pixelScaleOverride: Double?
    ) async throws -> CapturedBitmapFrame {
        try lock.withLock { state in
            guard state.permission else {
                throw ScreenCaptureError.permissionDenied
            }
            state.captureCount += 1
            return state.frame
        }
    }
}

private struct ScriptedPipelineTextRecognizer: TextRecognizing {
    var boxes: [RecognizedTextBox]
    var shouldThrow: Bool = false

    func recognizeText(in cgImage: CGImage) async throws -> [RecognizedTextBox] {
        if shouldThrow {
            throw NSError(domain: "VisionTest", code: 9, userInfo: [NSLocalizedDescriptionKey: "Recognizer offline"])
        }
        return boxes
    }
}

// MARK: - ROICropperAndPipelineTests

final class ROICropperAndPipelineTests: XCTestCase {
    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    func testStandardCropCapsAt1024PxDenseAt640PxAndRetryAt512PxInMemoryPNGZeroDiskWrites() throws {
        let cropper = ROICropper()

        // Snapshot ephemeral-roi directory state before running all crops to assert 0 disk writes.
        let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        let ephemeralROIDir = cachesURL?.appendingPathComponent("app.skydive/ephemeral-roi", isDirectory: true)
        let preExistingCount = Self.directoryEntryCount(at: ephemeralROIDir)

        // 2x Retina display bitmap: 1600x1000 Quartz pt -> 3200x2000 px.
        let displayBoundsPt = CGRect(x: 100, y: 50, width: 1_600, height: 1_000)
        let sourceBitmap = try Self.makeGradientCGImage(widthPx: 3_200, heightPx: 2_000)

        // 0. `.omitted` produces nil.
        XCTAssertNil(
            cropper.cropAndEncodePNG(
                from: sourceBitmap,
                sourceBoundsQuartzPt: displayBoundsPt,
                scope: .omitted
            )
        )

        // 1. Standard `.focusedWindowOrDirtyROI(maxLongestEdgePx: 1024)` on a 1280x720 pt (2560x1440 px) window
        //    downscales longest edge to exact 1024x576 px and encodes valid in-memory PNG.
        let windowRectPt = CGRect(x: 200, y: 100, width: 1_280, height: 720)
        let standardCrop = try XCTUnwrap(
            cropper.cropAndEncodePNG(
                from: sourceBitmap,
                sourceBoundsQuartzPt: displayBoundsPt,
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredROIQuartzPt: windowRectPt,
                cropID: "roi_current"
            )
        )
        XCTAssertEqual(standardCrop.cropTransform.cropID, "roi_current")
        XCTAssertEqual(standardCrop.cropTransform.originPt, CGPoint(x: 200, y: 100))
        XCTAssertEqual(standardCrop.cropTransform.sizePt, CGSize(width: 1_280, height: 720))
        XCTAssertEqual(standardCrop.cropTransform.imageSizePx, CGSize(width: 1_024, height: 576))
        XCTAssertTrue(standardCrop.pngData.starts(with: Self.pngSignature))
        let decodedStandard = try XCTUnwrap(ROICropper.decodeCGImage(fromPNGData: standardCrop.pngData))
        XCTAssertEqual(decodedStandard.width, 1_024)
        XCTAssertEqual(decodedStandard.height, 576)

        // 2. Dense target `1:1` native crop `.denseTargetNativeCrop(..., maxSquarePx: 640)`:
        //    At 2x Retina, 640x640 native pixels spans exact 320x320 Quartz points centered on (700, 460).
        let denseCenterPt = CGPoint(x: 700, y: 460)
        let denseCrop = try XCTUnwrap(
            cropper.cropAndEncodePNG(
                from: sourceBitmap,
                sourceBoundsQuartzPt: displayBoundsPt,
                scope: .denseTargetNativeCrop(centerQuartzPt: denseCenterPt, maxSquarePx: 640),
                cropID: "roi_current"
            )
        )
        XCTAssertEqual(denseCrop.cropTransform.imageSizePx, CGSize(width: 640, height: 640))
        XCTAssertEqual(denseCrop.cropTransform.sizePt, CGSize(width: 320, height: 320))
        let mappedDenseCenter = denseCrop.cropTransform.quartzPoint(normalizedX: 0.5, normalizedY: 0.5)
        XCTAssertLessThanOrEqual(abs(mappedDenseCenter.x - denseCenterPt.x), 0.5)
        XCTAssertLessThanOrEqual(abs(mappedDenseCenter.y - denseCenterPt.y), 0.5)
        let decodedDense = try XCTUnwrap(ROICropper.decodeCGImage(fromPNGData: denseCrop.pngData))
        XCTAssertEqual(decodedDense.width, 640)
        XCTAssertEqual(decodedDense.height, 640)

        // 3. Attempt-1 zero-delta retry tight crop `.postVerifyRetryTightCrop(..., maxSquarePx: 512)`:
        //    Around a 120x36 pt button at (500, 300), produces an exact 512x512 px (256x256 pt at 2x) PNG crop.
        let buttonTargetPt = CGRect(x: 500, y: 300, width: 120, height: 36)
        let retryCrop = try XCTUnwrap(
            cropper.cropAndEncodePNG(
                from: sourceBitmap,
                sourceBoundsQuartzPt: displayBoundsPt,
                scope: .postVerifyRetryTightCrop(targetRectQuartzPt: buttonTargetPt, maxSquarePx: 512),
                cropID: "roi_current"
            )
        )
        XCTAssertEqual(retryCrop.cropTransform.imageSizePx, CGSize(width: 512, height: 512))
        XCTAssertEqual(retryCrop.cropTransform.sizePt, CGSize(width: 256, height: 256))
        XCTAssertTrue(retryCrop.cropTransform.boundsPt.contains(buttonTargetPt))
        let decodedRetry = try XCTUnwrap(ROICropper.decodeCGImage(fromPNGData: retryCrop.pngData))
        XCTAssertEqual(decodedRetry.width, 512)
        XCTAssertEqual(decodedRetry.height, 512)

        // Oversized retry target (500x500 pt = 1000x1000 px > 512 px) downscales cleanly to 512x512 px.
        let hugeTargetPt = CGRect(x: 300, y: 200, width: 500, height: 500)
        let oversizedRetry = try XCTUnwrap(
            cropper.cropAndEncodePNG(
                from: sourceBitmap,
                sourceBoundsQuartzPt: displayBoundsPt,
                scope: .postVerifyRetryTightCrop(targetRectQuartzPt: hugeTargetPt, maxSquarePx: 512)
            )
        )
        XCTAssertEqual(oversizedRetry.cropTransform.imageSizePx, CGSize(width: 512, height: 512))

        // Confirm 0 disk writes into ephemeral-roi cache directory.
        let postCount = Self.directoryEntryCount(at: ephemeralROIDir)
        XCTAssertEqual(postCount, preExistingCount)
    }

    func testMultimodalPerceptionServiceComposesAXVisionAndROIPerSection5_4AndFailsClosedOnImagelessCanvas() async throws {
        let windowBounds = CGRect(x: 100, y: 80, width: 800, height: 600)
        let windowImage = try Self.makeGradientCGImage(widthPx: 1_600, heightPx: 1_200)
        let bitmapFrame = CapturedBitmapFrame(
            cgImage: windowImage,
            metadata: CapturedFrameMetadata(
                frameSequence: 1,
                displayID: 1,
                windowID: 201,
                capturedAtContinuousTicks: 1_000,
                pixelWidth: 1_600,
                pixelHeight: 1_200,
                backingScaleFactor: 2.0,
                contentRectQuartzPt: windowBounds
            )
        )

        // Case 1: Rich AX (>= 8 controls) + matched non-visual action utterance -> 0 screen captures, 0 ROI PNG.
        let richTitles = ["New", "Open", "Save", "Export", "Close", "Undo", "Redo", "Find"]
        let richAXDriver = StaticAXDriver(windowBounds: windowBounds, buttonTitles: richTitles)
        let richScreenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let richService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(
                registry: AXElementRegistry(testDriver: richAXDriver, clock: PipelinePerceptionClock())
            ),
            screenCaptureService: ScreenCaptureService(driver: richScreenDriver),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: []))
        )

        let pureAXSnap = await richService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 1,
                userUtterance: "Click Save",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertEqual(richScreenDriver.captureCount(), 0)
        XCTAssertNil(pureAXSnap.roiImagePNG)
        XCTAssertNil(pureAXSnap.roiCrop)
        XCTAssertFalse(pureAXSnap.requiresVisualCanvasGrounding)
        XCTAssertEqual(pureAXSnap.windowBoundsQuartzPt, windowBounds)

        // Case 2: Non-AX canvas (0 AX controls) + 6 toolbar OCR labels + zero-text chart target ("Click cyan bar"):
        // - Vision backend (`backendAcceptsStillImages == true`): attaches `roi_current` PNG (<= 1024 px).
        // - Text-only backend (`backendAcceptsStillImages == false`): strips `roiImagePNG` and sets `requiresVisualCanvasGrounding == true`.
        let sixToolbarBoxes = (1...6).map { idx in
            RecognizedTextBox(
                text: "ToolbarItem\(idx)",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: CGRect(
                    x: 0.05 * CGFloat(idx),
                    y: 0.90,
                    width: 0.10,
                    height: 0.05
                )
            )
        }
        let canvasAXDriver = StaticAXDriver(windowBounds: windowBounds, buttonTitles: [])
        let canvasScreenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let canvasService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(
                registry: AXElementRegistry(testDriver: canvasAXDriver, clock: PipelinePerceptionClock())
            ),
            screenCaptureService: ScreenCaptureService(driver: canvasScreenDriver),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: sixToolbarBoxes))
        )

        let visionGroundedSnap = await canvasService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 2,
                userUtterance: "Click cyan bar",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertEqual(visionGroundedSnap.ocrStandaloneCount, 6)
        XCTAssertTrue(visionGroundedSnap.requiresVisualCanvasGrounding)
        let attachedPNG = try XCTUnwrap(visionGroundedSnap.roiImagePNG)
        XCTAssertTrue(attachedPNG.starts(with: Self.pngSignature))
        XCTAssertEqual(visionGroundedSnap.roiCrop?.cropID, "roi_current")
        XCTAssertEqual(visionGroundedSnap.roiCrop?.imageSizePx, CGSize(width: 1_024, height: 768))

        let imagelessBlockedSnap = await canvasService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 3,
                userUtterance: "Click cyan bar",
                backendAcceptsStillImages: false
            )
        )
        XCTAssertTrue(imagelessBlockedSnap.requiresVisualCanvasGrounding)
        XCTAssertNil(imagelessBlockedSnap.roiImagePNG)
        XCTAssertNil(imagelessBlockedSnap.roiCrop)

        // Case 3: Attempt-1 retry target attaches a 512x512 px tight retry PNG crop.
        let retrySnap = await canvasService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 4,
                userUtterance: "Click cyan bar",
                backendAcceptsStillImages: true,
                retryTargetRectQuartzPt: CGRect(x: 350, y: 300, width: 80, height: 40)
            )
        )
        XCTAssertEqual(retrySnap.roiCrop?.imageSizePx, CGSize(width: 512, height: 512))
        XCTAssertNotNil(retrySnap.roiImagePNG)

        // Case 4: Recognizer throw on sparse AX (R2-B1 Precedence 3): records error, 0 #oM candidates,
        // attaches ROI PNG when vision-capable, and flags requiresVisualCanvasGrounding when imageless.
        let throwingService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(
                registry: AXElementRegistry(testDriver: canvasAXDriver, clock: PipelinePerceptionClock())
            ),
            screenCaptureService: ScreenCaptureService(driver: PipelineScreenDriver(frame: bitmapFrame)),
            visionSupplementer: VisionSupplementer(
                recognizer: ScriptedPipelineTextRecognizer(boxes: [], shouldThrow: true)
            )
        )
        let throwVisionSnap = await throwingService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 5,
                userUtterance: "Export CSV",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertNotNil(throwVisionSnap.visionRecognitionErrorDescription)
        XCTAssertEqual(throwVisionSnap.ocrStandaloneCount, 0)
        XCTAssertNotNil(throwVisionSnap.roiImagePNG)

        let throwImagelessSnap = await throwingService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 6,
                userUtterance: "Export CSV",
                backendAcceptsStillImages: false
            )
        )
        XCTAssertNotNil(throwImagelessSnap.visionRecognitionErrorDescription)
        XCTAssertEqual(throwImagelessSnap.ocrStandaloneCount, 0)
        XCTAssertTrue(throwImagelessSnap.requiresVisualCanvasGrounding)
        XCTAssertNil(throwImagelessSnap.roiImagePNG)
    }

    func testSingleWindowShadowPaddingStrippedToExactWindowBoundsWhileUnpaddedPathStaysUnchanged() async throws {
        let windowBounds = CGRect(x: 420, y: 260, width: 600, height: 423)
        let localCard1 = CGRect(x: 24, y: 52, width: 260, height: 56)
        let expectedGlobalCard1 = CGRect(
            x: windowBounds.minX + localCard1.minX,
            y: windowBounds.minY + localCard1.minY,
            width: localCard1.width,
            height: localCard1.height
        )

        // 1. Asymmetric macOS single-window drop shadow (`640x463 px` around `600x423 pt` window:
        //    left=20, right=20, top=8, bottom=32 translucent shadow with alpha=64).
        let asymmetricShadowImg = try Self.makeShadowPaddedWindowCGImage(
            totalWidthPx: 640,
            totalHeightPx: 463,
            windowOriginInImagePx: CGPoint(x: 20, y: 8),
            windowSizePx: CGSize(width: 600, height: 423),
            localMarkerRectPx: localCard1,
            shadowAlpha: 64
        )
        let asymmetricFrame = CapturedBitmapFrame(
            cgImage: asymmetricShadowImg,
            metadata: CapturedFrameMetadata(
                frameSequence: 1,
                displayID: 1,
                windowID: 201,
                capturedAtContinuousTicks: 2_000,
                pixelWidth: 640,
                pixelHeight: 463,
                backingScaleFactor: 1.0,
                contentRectQuartzPt: windowBounds
            )
        )

        let axDriver = StaticAXDriver(windowBounds: windowBounds, buttonTitles: [])
        let asymScreenService = ScreenCaptureService(driver: PipelineScreenDriver(frame: asymmetricFrame))
        let asymMultimodal = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(
                registry: AXElementRegistry(testDriver: axDriver, clock: PipelinePerceptionClock())
            ),
            screenCaptureService: asymScreenService,
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: []))
        )

        let asymSnap = await asymMultimodal.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 10,
                userUtterance: "上部カードに注釈を表示してください",
                backendAcceptsStillImages: true
            )
        )
        let asymCrop = try XCTUnwrap(asymSnap.roiCrop)
        let asymPNG = try XCTUnwrap(asymSnap.roiImagePNG)
        let decodedAsym = try XCTUnwrap(ROICropper.decodeCGImage(fromPNGData: asymPNG))
        XCTAssertEqual(decodedAsym.width, 600)
        XCTAssertEqual(decodedAsym.height, 423)
        XCTAssertEqual(asymCrop.boundsPt, windowBounds)
        XCTAssertEqual(asymCrop.imageSizePx, CGSize(width: 600, height: 423))

        let measuredMarkerNorm = try XCTUnwrap(Self.measureCyanMarkerNormalizedRect(in: decodedAsym))
        let mappedGlobalCard = asymCrop.quartzRect(fromNormalizedRect: measuredMarkerNorm)
        XCTAssertEqual(mappedGlobalCard.minX, expectedGlobalCard1.minX, accuracy: 0.5)
        XCTAssertEqual(mappedGlobalCard.minY, expectedGlobalCard1.minY, accuracy: 0.5)
        XCTAssertEqual(mappedGlobalCard.width, expectedGlobalCard1.width, accuracy: 0.5)
        XCTAssertEqual(mappedGlobalCard.height, expectedGlobalCard1.height, accuracy: 0.5)

        let mappedCenter = asymCrop.quartzPoint(
            normalizedX: Double(measuredMarkerNorm.midX),
            normalizedY: Double(measuredMarkerNorm.midY)
        )
        XCTAssertEqual(mappedCenter.x, expectedGlobalCard1.midX, accuracy: 0.5)
        XCTAssertEqual(mappedCenter.y, expectedGlobalCard1.midY, accuracy: 0.5)

        // 2. Symmetric 20 px opaque padding (`640x463 px` around `600x423 pt` window) via `captureROIPNG`.
        let symmetricShadowImg = try Self.makeShadowPaddedWindowCGImage(
            totalWidthPx: 640,
            totalHeightPx: 463,
            windowOriginInImagePx: CGPoint(x: 20, y: 20),
            windowSizePx: CGSize(width: 600, height: 423),
            localMarkerRectPx: localCard1,
            shadowAlpha: 255
        )
        let symService = ScreenCaptureService(
            driver: PipelineScreenDriver(
                frame: CapturedBitmapFrame(
                    cgImage: symmetricShadowImg,
                    metadata: CapturedFrameMetadata(
                        frameSequence: 2,
                        displayID: 1,
                        windowID: 201,
                        capturedAtContinuousTicks: 2_100,
                        pixelWidth: 640,
                        pixelHeight: 463,
                        backingScaleFactor: 1.0,
                        contentRectQuartzPt: windowBounds
                    )
                )
            )
        )
        let symCapturedCandidate = await symService.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
            preferredWindowID: 201,
            preferredWindowBoundsQuartzPt: windowBounds,
            cropID: "roi_current",
            pixelScaleOverride: 1.0
        )
        let symCaptured = try XCTUnwrap(symCapturedCandidate)
        let decodedSym = try XCTUnwrap(ROICropper.decodeCGImage(fromPNGData: symCaptured.pngData))
        XCTAssertEqual(decodedSym.width, 600)
        XCTAssertEqual(decodedSym.height, 423)
        XCTAssertEqual(symCaptured.crop.boundsPt, windowBounds)
        let symMarkerNorm = try XCTUnwrap(Self.measureCyanMarkerNormalizedRect(in: decodedSym))
        let symMapped = symCaptured.crop.quartzRect(fromNormalizedRect: symMarkerNorm)
        XCTAssertEqual(symMapped.minX, expectedGlobalCard1.minX, accuracy: 0.5)
        XCTAssertEqual(symMapped.minY, expectedGlobalCard1.minY, accuracy: 0.5)

        // 3. Unpadded `600x423 px` capture path remains an exact O(1) pass-through.
        let unpaddedImg = try Self.makeShadowPaddedWindowCGImage(
            totalWidthPx: 600,
            totalHeightPx: 423,
            windowOriginInImagePx: .zero,
            windowSizePx: CGSize(width: 600, height: 423),
            localMarkerRectPx: localCard1,
            shadowAlpha: 255
        )
        let unpaddedFrame = CapturedBitmapFrame(
            cgImage: unpaddedImg,
            metadata: CapturedFrameMetadata(
                frameSequence: 3,
                displayID: 1,
                windowID: 201,
                capturedAtContinuousTicks: 2_200,
                pixelWidth: 600,
                pixelHeight: 423,
                backingScaleFactor: 1.0,
                contentRectQuartzPt: windowBounds
            )
        )
        let strippedUnpadded = ScreenCaptureService.stripSingleWindowShadowPaddingIfPresent(unpaddedFrame)
        XCTAssertEqual(strippedUnpadded.cgImage.width, 600)
        XCTAssertEqual(strippedUnpadded.cgImage.height, 423)
        XCTAssertEqual(strippedUnpadded.metadata.contentRectQuartzPt, windowBounds)
    }

    func testColdAXBootstrapBoundedSingleRetryRecoversColdAppKitSkipsNonTimeoutEmptyAndCapsHungAppAtOneRetryWithOCRFallback() async throws {
        let windowBounds = CGRect(x: 100, y: 80, width: 800, height: 600)
        let windowImage = try Self.makeGradientCGImage(widthPx: 1_600, heightPx: 1_200)
        let bitmapFrame = CapturedBitmapFrame(
            cgImage: windowImage,
            metadata: CapturedFrameMetadata(
                frameSequence: 1,
                displayID: 1,
                windowID: 201,
                capturedAtContinuousTicks: 3_000,
                pixelWidth: 1_600,
                pixelHeight: 1_200,
                backingScaleFactor: 2.0,
                contentRectQuartzPt: windowBounds
            )
        )
        let richTitles = ["New", "Open", "Save", "Export", "Close", "Undo", "Redo", "Find"]
        let fallbackOCRBoxes = [
            RecognizedTextBox(
                text: "Save",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: CGRect(x: 0.10, y: 0.80, width: 0.14, height: 0.06)
            )
        ]

        // Branch (a): Attempt 1 `copyRoots` returns `.ipcTimeout` (`isPartialSnapshot == true, candidates == []`) ->
        // attempt 2 succeeds with AX candidates -> returns recovered AX candidates (`copyRoots` called exactly 2 times).
        let coldAXDriver = StaticAXDriver(
            windowBounds: windowBounds,
            buttonTitles: richTitles,
            initialCopyRootsFailures: [.ipcTimeout]
        )
        let coldRegistry = AXElementRegistry(testDriver: coldAXDriver, clock: PipelinePerceptionClock())
        let coldScreenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let coldService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(registry: coldRegistry),
            screenCaptureService: ScreenCaptureService(driver: coldScreenDriver),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: fallbackOCRBoxes)),
            coldAXBootstrapRetryDelay: .zero
        )
        let configuredDelay = await coldService.coldAXBootstrapRetryDelay
        XCTAssertEqual(configuredDelay, .zero)

        let recoveredSnap = await coldService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 30,
                userUtterance: "Click Save",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertEqual(coldAXDriver.copyRootsCallCount(), 2)
        XCTAssertFalse(recoveredSnap.isPartialSnapshot)
        XCTAssertEqual(recoveredSnap.candidates.count, richTitles.count)
        XCTAssertEqual(recoveredSnap.candidates.compactMap(\.title), richTitles)
        XCTAssertTrue(recoveredSnap.candidates.allSatisfy(\.isAXCandidate))
        let registeredRecoveredCount = await coldRegistry.registeredCandidateCount(forEpoch: 30)
        XCTAssertEqual(registeredRecoveredCount, richTitles.count)
        XCTAssertEqual(coldScreenDriver.captureCount(), 0)

        // Branch (b): Attempt 1 returns `isPartialSnapshot == false, candidates == []` (non-timeout empty canvas) ->
        // NO retry (`copyRoots` called exactly 1 time).
        let emptyCanvasAXDriver = StaticAXDriver(windowBounds: windowBounds, buttonTitles: [])
        let emptyCanvasScreenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let emptyCanvasService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(
                registry: AXElementRegistry(testDriver: emptyCanvasAXDriver, clock: PipelinePerceptionClock())
            ),
            screenCaptureService: ScreenCaptureService(driver: emptyCanvasScreenDriver),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: fallbackOCRBoxes)),
            coldAXBootstrapRetryDelay: .zero
        )

        let emptyCanvasSnap = await emptyCanvasService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 31,
                userUtterance: "Click Save",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertEqual(emptyCanvasAXDriver.copyRootsCallCount(), 1)
        XCTAssertFalse(emptyCanvasSnap.isPartialSnapshot)

        // Branch (c): Attempt 1 and attempt 2 both return `.ipcTimeout` (hung app) ->
        // stops at 1 retry (`copyRoots` called exactly 2 times), preserves `isPartialSnapshot == true`,
        // and still runs Vision OCR fallback cleanly.
        let hungAXDriver = StaticAXDriver(
            windowBounds: windowBounds,
            buttonTitles: richTitles,
            initialCopyRootsFailures: [.ipcTimeout, .ipcTimeout]
        )
        let hungScreenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let hungService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(
                registry: AXElementRegistry(testDriver: hungAXDriver, clock: PipelinePerceptionClock())
            ),
            screenCaptureService: ScreenCaptureService(driver: hungScreenDriver),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: fallbackOCRBoxes)),
            coldAXBootstrapRetryDelay: .zero
        )

        let hungSnap = await hungService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 32,
                userUtterance: "Click Save",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertEqual(hungAXDriver.copyRootsCallCount(), 2)
        XCTAssertTrue(hungSnap.isPartialSnapshot)
        XCTAssertEqual(hungScreenDriver.captureCount(), 1)
        XCTAssertEqual(hungSnap.ocrStandaloneCount, 1)
        XCTAssertEqual(hungSnap.candidates.count, 1)
        XCTAssertEqual(hungSnap.candidates.first?.id, "#o1")
        XCTAssertEqual(hungSnap.candidates.first?.isOCRCandidate, true)
        XCTAssertEqual(hungSnap.candidates.first?.title, "Save")

        // Branch (d): Attempt 1 returns `isPartialSnapshot == true` with only 2 partial candidates (`< 16`,
        // simulated `.ipcTimeout` on child nodes after `btn-0` and `btn-1`) ->
        // retries once and adopts the full attempt-2 snapshot (`copyRoots` called exactly 2 times).
        XCTAssertEqual(MultimodalPerceptionService.coldAXPartialRetryCandidateCeiling, 16)
        let attemptOneTimedOutAfterTwoNodes = Set((2..<richTitles.count).map { "btn-\($0)" })
        let sparsePartialAXDriver = StaticAXDriver(
            windowBounds: windowBounds,
            buttonTitles: richTitles,
            timedOutNodeIDsByAttempt: [1: attemptOneTimedOutAfterTwoNodes]
        )
        let sparsePartialRegistry = AXElementRegistry(
            testDriver: sparsePartialAXDriver,
            clock: PipelinePerceptionClock()
        )
        let sparsePartialScreenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let sparsePartialService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(registry: sparsePartialRegistry),
            screenCaptureService: ScreenCaptureService(driver: sparsePartialScreenDriver),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: fallbackOCRBoxes)),
            coldAXBootstrapRetryDelay: .zero
        )

        let sparsePartialSnap = await sparsePartialService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 33,
                userUtterance: "Click Save",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertEqual(sparsePartialAXDriver.copyRootsCallCount(), 2)
        XCTAssertFalse(sparsePartialSnap.isPartialSnapshot)
        XCTAssertEqual(sparsePartialSnap.candidates.count, richTitles.count)
        XCTAssertEqual(sparsePartialSnap.candidates.compactMap(\.title), richTitles)
        XCTAssertTrue(sparsePartialSnap.candidates.allSatisfy(\.isAXCandidate))
        let registeredSparsePartialCount = await sparsePartialRegistry.registeredCandidateCount(forEpoch: 33)
        XCTAssertEqual(registeredSparsePartialCount, richTitles.count)
        XCTAssertEqual(sparsePartialScreenDriver.captureCount(), 0)

        // Branch (e): Attempt 1 returns `isPartialSnapshot == true` with `>= 16` candidates (16 buttons
        // plus a timed-out 17th child node) -> does NOT retry (`copyRoots` called exactly 1 time).
        let ceiling = MultimodalPerceptionService.coldAXPartialRetryCandidateCeiling
        let largePartialTitles = ["Save"] + (2...ceiling).map { "Action\($0)" } + ["TimedOutTail"]
        let largePartialAXDriver = StaticAXDriver(
            windowBounds: windowBounds,
            buttonTitles: largePartialTitles,
            timedOutNodeIDsByAttempt: [1: ["btn-\(ceiling)"]]
        )
        let largePartialRegistry = AXElementRegistry(
            testDriver: largePartialAXDriver,
            clock: PipelinePerceptionClock()
        )
        let largePartialScreenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let largePartialService = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(registry: largePartialRegistry),
            screenCaptureService: ScreenCaptureService(driver: largePartialScreenDriver),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: [])),
            coldAXBootstrapRetryDelay: .zero
        )

        let largePartialSnap = await largePartialService.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 34,
                userUtterance: "Click Save",
                backendAcceptsStillImages: true
            )
        )
        XCTAssertEqual(largePartialAXDriver.copyRootsCallCount(), 1)
        XCTAssertTrue(largePartialSnap.isPartialSnapshot)
        XCTAssertEqual(largePartialSnap.candidates.count, ceiling)
        XCTAssertTrue(largePartialSnap.candidates.allSatisfy(\.isAXCandidate))
        let registeredLargePartialCount = await largePartialRegistry.registeredCandidateCount(forEpoch: 34)
        XCTAssertEqual(registeredLargePartialCount, ceiling)
    }

    func testCaptureVerificationDigestAndLumaSkipsStillCaptureOnPureAXMutationOrWindowSwitchAndCapturesWhenUnchangedOrUnseeded() async throws {
        let windowBounds = CGRect(x: 100, y: 80, width: 800, height: 600)
        let targetButtonRect = CGRect(x: 120, y: 120, width: 160, height: 28)
        let windowImage = try Self.makeGradientCGImage(widthPx: 1_600, heightPx: 1_200)
        let bitmapFrame = CapturedBitmapFrame(
            cgImage: windowImage,
            metadata: CapturedFrameMetadata(
                frameSequence: 1,
                displayID: 1,
                windowID: 201,
                capturedAtContinuousTicks: 4_000,
                pixelWidth: 1_600,
                pixelHeight: 1_200,
                backingScaleFactor: 2.0,
                contentRectQuartzPt: windowBounds
            )
        )
        let expectedStillLuma = FrameDiffTracker().computeLumaGrid(
            from: windowImage,
            sourceBoundsQuartzPt: windowBounds,
            atContinuousTicks: 4_000
        )

        let initialTitles = ["Toggle: Off", "Open", "Save", "Export", "Close", "Undo", "Redo", "Find"]
        let axDriver = MutableVerificationAXDriver(
            windowID: 201,
            windowBounds: windowBounds,
            buttonTitles: initialTitles
        )
        let screenDriver = PipelineScreenDriver(frame: bitmapFrame)
        let service = MultimodalPerceptionService(
            axSnapshotter: AXSnapshotter(
                registry: AXElementRegistry(testDriver: axDriver, clock: PipelinePerceptionClock())
            ),
            screenCaptureService: ScreenCaptureService(
                driver: screenDriver,
                transientStillCaptureRetryDelay: .zero
            ),
            visionSupplementer: VisionSupplementer(recognizer: ScriptedPipelineTextRecognizer(boxes: [])),
            coldAXBootstrapRetryDelay: .zero
        )

        // (b.1) Direct call for an epoch without a prior captureMultimodalSnapshot -> calls captureStillImage and returns fresh lumaGrid.
        let unseededSample = await service.captureVerificationDigestAndLuma(
            epoch: 40,
            targetWindowID: 201,
            targetRectQuartzPt: targetButtonRect
        )
        XCTAssertEqual(screenDriver.captureCount(), 1)
        XCTAssertEqual(unseededSample.lumaGrid, expectedStillLuma)

        // Seed epoch 41 via captureMultimodalSnapshot (rich pure-AX -> 0 still captures during snapshot).
        let preSnap41 = await service.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 41,
                userUtterance: "Click Toggle",
                backendAcceptsStillImages: true
            )
        )
        let preDigest41 = AXSnapshotDigest.compute(from: preSnap41)
        XCTAssertEqual(screenDriver.captureCount(), 1)

        // (b.2) Pure-AX unchanged (e.g. pre-action luma sampling or silent UI) -> calls captureStillImage and returns fresh lumaGrid.
        let unchangedSample = await service.captureVerificationDigestAndLuma(
            epoch: 41,
            targetWindowID: 201,
            targetRectQuartzPt: targetButtonRect
        )
        XCTAssertEqual(screenDriver.captureCount(), 2)
        XCTAssertEqual(unchangedSample.axDigest, preDigest41)
        XCTAssertEqual(unchangedSample.lumaGrid, expectedStillLuma)

        // (a.1) Pure-AX mutated (!isPartialSnapshot && !candidates.isEmpty) for epoch 41 -> skips captureStillImage (0 extra still captures).
        axDriver.update { state in
            state.buttonTitles[0] = "Toggle: On"
        }
        let countBeforePureAXMutation = screenDriver.captureCount()
        let mutatedSample = await service.captureVerificationDigestAndLuma(
            epoch: 41,
            targetWindowID: 201,
            targetRectQuartzPt: targetButtonRect
        )
        XCTAssertEqual(screenDriver.captureCount(), countBeforePureAXMutation)
        XCTAssertNotEqual(mutatedSample.axDigest, preDigest41)

        // Guard check: if post-action AX walk is partial (isPartialSnapshot == true) without window switch, still captures fresh lumaGrid.
        axDriver.update { state in
            state.buttonTitles[0] = "Toggle: Partial"
            state.forceTimeoutOnButton0 = true
        }
        let partialSample = await service.captureVerificationDigestAndLuma(
            epoch: 41,
            targetWindowID: 201,
            targetRectQuartzPt: targetButtonRect
        )
        XCTAssertEqual(screenDriver.captureCount(), countBeforePureAXMutation + 1)
        XCTAssertEqual(partialSample.lumaGrid, expectedStillLuma)

        // (a.2) windowSwitched == true after captureMultimodalSnapshot(epoch: 42) -> skips captureStillImage (0 extra still captures),
        //       even when the newly focused window has 0 AX candidates.
        axDriver.update { state in
            state.forceTimeoutOnButton0 = false
            state.windowID = 201
            state.buttonTitles = initialTitles
        }
        _ = await service.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 42,
                userUtterance: "Open Canvas Window",
                backendAcceptsStillImages: true
            )
        )
        let countBeforeWindowSwitch = screenDriver.captureCount()
        axDriver.update { state in
            state.windowID = 309
            state.buttonTitles = []
        }
        let switchedSample = await service.captureVerificationDigestAndLuma(
            epoch: 42,
            targetWindowID: 201,
            targetRectQuartzPt: targetButtonRect
        )
        XCTAssertEqual(screenDriver.captureCount(), countBeforeWindowSwitch)
        XCTAssertEqual(switchedSample.axDigest.windowID, 309)

        // (b.3) Canvas / silent UI (0 AX controls, pure-AX unchanged after captureMultimodalSnapshot(epoch: 43)) -> calls captureStillImage.
        _ = await service.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 43,
                userUtterance: "Click cyan bar",
                backendAcceptsStillImages: true
            )
        )
        let countAfterCanvasSnap = screenDriver.captureCount()
        let canvasVerifySample = await service.captureVerificationDigestAndLuma(
            epoch: 43,
            targetWindowID: 309,
            targetRectQuartzPt: targetButtonRect
        )
        XCTAssertEqual(screenDriver.captureCount(), countAfterCanvasSnap + 1)
        XCTAssertEqual(canvasVerifySample.lumaGrid, expectedStillLuma)
    }

    // MARK: - Helpers

    private static func makeShadowPaddedWindowCGImage(
        totalWidthPx: Int,
        totalHeightPx: Int,
        windowOriginInImagePx: CGPoint,
        windowSizePx: CGSize,
        localMarkerRectPx: CGRect,
        shadowAlpha: UInt8
    ) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = totalWidthPx * 4
        var rgba = [UInt8](repeating: 0, count: totalHeightPx * bytesPerRow)

        let winMinX = Int(windowOriginInImagePx.x.rounded())
        let winMinY = Int(windowOriginInImagePx.y.rounded())
        let winMaxX = winMinX + Int(windowSizePx.width.rounded())
        let winMaxY = winMinY + Int(windowSizePx.height.rounded())

        let cardMinX = winMinX + Int(localMarkerRectPx.minX.rounded())
        let cardMinY = winMinY + Int(localMarkerRectPx.minY.rounded())
        let cardMaxX = cardMinX + Int(localMarkerRectPx.width.rounded())
        let cardMaxY = cardMinY + Int(localMarkerRectPx.height.rounded())

        for y in 0..<totalHeightPx {
            for x in 0..<totalWidthPx {
                let off = (y * totalWidthPx + x) * 4
                if x >= cardMinX, x < cardMaxX, y >= cardMinY, y < cardMaxY {
                    rgba[off] = 56
                    rgba[off + 1] = 217
                    rgba[off + 2] = 245
                    rgba[off + 3] = 255
                } else if x >= winMinX, x < winMaxX, y >= winMinY, y < winMaxY {
                    rgba[off] = 13
                    rgba[off + 1] = 19
                    rgba[off + 2] = 26
                    rgba[off + 3] = 255
                } else {
                    rgba[off] = 0
                    rgba[off + 1] = 0
                    rgba[off + 2] = 0
                    rgba[off + 3] = shadowAlpha
                }
            }
        }

        return try rgba.withUnsafeMutableBytes { rawBuf -> CGImage in
            let base = try XCTUnwrap(rawBuf.baseAddress)
            let ctx = try XCTUnwrap(
                CGContext(
                    data: base,
                    width: totalWidthPx,
                    height: totalHeightPx,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            return try XCTUnwrap(ctx.makeImage())
        }
    }

    private static func measureCyanMarkerNormalizedRect(in cgImage: CGImage) -> CGRect? {
        let w = cgImage.width
        let h = cgImage.height
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: h * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        var minX = Int.max
        var maxX = Int.min
        var minY = Int.max
        var maxY = Int.min
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                if rgba[off + 1] > 180 && rgba[off + 2] > 200 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard minX <= maxX, minY <= maxY else { return nil }
        return CGRect(
            x: CGFloat(minX) / CGFloat(w),
            y: CGFloat(minY) / CGFloat(h),
            width: CGFloat(maxX - minX + 1) / CGFloat(w),
            height: CGFloat(maxY - minY + 1) / CGFloat(h)
        )
    }

    private static func makeGradientCGImage(widthPx: Int, heightPx: Int) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        if let raw = ctx.data {
            let ptr = raw.assumingMemoryBound(to: UInt8.self)
            for y in 0..<heightPx {
                let row = ptr + y * widthPx * 4
                let g = UInt8((y * 255) / max(1, heightPx - 1))
                for x in 0..<widthPx {
                    let r = UInt8((x * 255) / max(1, widthPx - 1))
                    row[x * 4 + 0] = r
                    row[x * 4 + 1] = g
                    row[x * 4 + 2] = 140
                    row[x * 4 + 3] = 255
                }
            }
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    private static func directoryEntryCount(at url: URL?) -> Int {
        guard let url,
              FileManager.default.fileExists(atPath: url.path),
              let contents = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return 0
        }
        return contents.count
    }
}
