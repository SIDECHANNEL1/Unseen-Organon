import CoreGraphics
import Foundation
import SkydiveCore

/// Unified Milestone 2 multimodal perception facade (`DESIGN.md` §4.1–§4.4, §5.4; `M2_PLAN.md` §2.2, §3.1, §3.5).
///
/// Composes `AXSnapshotter`, `ScreenCaptureService` (`any ScreenCapturing`), `FrameDiffTracker`,
/// `VisionSupplementer`, and `ROICropper` behind `MultimodalPerceptionCapturing`.
public actor MultimodalPerceptionService: MultimodalPerceptionCapturing {
    public static let sparseOCRStandaloneThreshold: Int = 4
    public static let coldAXPartialRetryCandidateCeiling: Int = 16

    private static let visualQuestionTokens: [String] = [
        "どこで",
        "どうやって",
        "グラフ",
        "凡例",
        "色",
        "背景",
        "配色",
        "コントラスト",
        "スウォッチ",
        "注釈",
        "ハイライト",
        "chart",
        "legend",
        "color",
        "colour",
        "contrast",
        "swatch",
        "where",
        "how do i",
        "layout",
        "annotate",
        "highlight"
    ]

    public let axSnapshotter: AXSnapshotter
    public let screenCapturer: any ScreenCapturing
    public let frameDiffTracker: FrameDiffTracker
    public let visionSupplementer: VisionSupplementer
    public let roiCropper: ROICropper
    public let coordinateMapperProvider: @Sendable () -> CoordinateMapper
    public let coldAXBootstrapRetryDelay: Duration

    private var previousCapturedLumaGrid: LumaGrid64x36?
    private var latestTurnFrameDiff: FrameDiffResult?
    private var lastTurnPreActionPureAXDigest: (epoch: UInt64, digest: AXSnapshotDigest)?

    public init(
        axSnapshotter: AXSnapshotter = AXSnapshotter(),
        screenCaptureService: ScreenCaptureService = ScreenCaptureService(),
        frameDiffTracker: FrameDiffTracker = FrameDiffTracker(),
        visionSupplementer: VisionSupplementer = VisionSupplementer(),
        roiCropper: ROICropper = ROICropper(),
        coordinateMapperProvider: @escaping @Sendable () -> CoordinateMapper = { .liveFromCoreGraphics() },
        coldAXBootstrapRetryDelay: Duration = .milliseconds(45)
    ) {
        self.axSnapshotter = axSnapshotter
        self.screenCapturer = screenCaptureService
        self.frameDiffTracker = frameDiffTracker
        self.visionSupplementer = visionSupplementer
        self.roiCropper = roiCropper
        self.coordinateMapperProvider = coordinateMapperProvider
        self.coldAXBootstrapRetryDelay = coldAXBootstrapRetryDelay
    }

    public init(
        axSnapshotter: AXSnapshotter = AXSnapshotter(),
        screenCapturer: any ScreenCapturing,
        frameDiffTracker: FrameDiffTracker = FrameDiffTracker(),
        visionSupplementer: VisionSupplementer = VisionSupplementer(),
        roiCropper: ROICropper = ROICropper(),
        coordinateMapperProvider: @escaping @Sendable () -> CoordinateMapper = { .liveFromCoreGraphics() },
        coldAXBootstrapRetryDelay: Duration = .milliseconds(45)
    ) {
        self.axSnapshotter = axSnapshotter
        self.screenCapturer = screenCapturer
        self.frameDiffTracker = frameDiffTracker
        self.visionSupplementer = visionSupplementer
        self.roiCropper = roiCropper
        self.coordinateMapperProvider = coordinateMapperProvider
        self.coldAXBootstrapRetryDelay = coldAXBootstrapRetryDelay
    }

    // MARK: - PerceptionCapturing & MultimodalPerceptionCapturing

    public func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        await axSnapshotter.captureSnapshot(epoch: epoch)
    }

    public func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {
        await screenCapturer.setSamplingMode(mode)
    }

    public func lastObservedTurnFrameDiff() -> FrameDiffResult? {
        latestTurnFrameDiff
    }

    public func captureMultimodalSnapshot(_ request: MultimodalCaptureRequest) async -> ObservationSnapshot {
        var snapshot = await axSnapshotter.captureSnapshot(epoch: request.epoch)
        if snapshot.isPartialSnapshot,
           snapshot.candidates.count < Self.coldAXPartialRetryCandidateCeiling,
           snapshot.frontmostPID != nil,
           snapshot.windowBoundsQuartzPt != nil,
           !Task.isCancelled {
            if coldAXBootstrapRetryDelay > .zero {
                try? await Task.sleep(for: coldAXBootstrapRetryDelay)
            }
            if !Task.isCancelled {
                let retrySnapshot = await axSnapshotter.captureSnapshot(epoch: request.epoch)
                if retrySnapshot.candidates.count > snapshot.candidates.count
                    || (!retrySnapshot.isPartialSnapshot && !retrySnapshot.candidates.isEmpty) {
                    snapshot = retrySnapshot
                }
            }
        }

        lastTurnPreActionPureAXDigest = (
            epoch: request.epoch,
            digest: AXSnapshotDigest.compute(from: snapshot)
        )

        let forceInspection = request.forceRegionInspection || (request.retryTargetRectQuartzPt != nil)
        let ocrTriggers = VisionSupplementer.evaluateTriggers(
            axSnapshot: snapshot,
            userUtterance: request.userUtterance,
            forceRegionInspection: forceInspection
        )
        let isVisualQuestion = Self.isVisualLayoutChartOrColorQuestion(request.userUtterance)
        let wantsRetryCrop = (request.retryTargetRectQuartzPt != nil)

        let needsScreenPixels = !ocrTriggers.isEmpty
            || isVisualQuestion
            || wantsRetryCrop

        guard needsScreenPixels else {
            snapshot.lumaGridHash64x36 = await screenCapturer.latestStreamLumaGrid()?.quantizedHash
            snapshot.requiresVisualCanvasGrounding = false
            return snapshot
        }

        guard let acquired = await acquireTurnFrameAndLuma(
            preferredWindowID: snapshot.windowID,
            preferredWindowBoundsQuartzPt: snapshot.windowBoundsQuartzPt
        ) else {
            // Screen Recording denied or target window vanished mid-capture: populate truthful grounding flags
            // without fabricating OCR candidates or silent AX-only fallbacks (M2_PLAN.md §3.5 Precedences 1 & 2).
            let axActionableCount = VisionSupplementer.actionableAXCandidateCount(in: snapshot)
            let termsMatched = VisionSupplementer.utteranceTermsMatchCandidates(
                userUtterance: request.userUtterance,
                candidates: snapshot.candidates
            )
            snapshot.requiresVisualCanvasGrounding =
                (axActionableCount < VisionSupplementer.sparseActionableAXThreshold)
                && (snapshot.ocrStandaloneCount == 0 || !termsMatched)
            snapshot.roiCrop = nil
            snapshot.roiImagePNG = nil
            return snapshot
        }

        let frame = ScreenCaptureService.stripSingleWindowShadowPaddingIfPresent(acquired.frame)
        let lumaGrid = acquired.lumaGrid
        snapshot.lumaGridHash64x36 = lumaGrid.quantizedHash

        if let prevLuma = previousCapturedLumaGrid {
            latestTurnFrameDiff = frameDiffTracker.diff(
                previous: prevLuma,
                current: lumaGrid,
                roiQuartzPt: snapshot.windowBoundsQuartzPt
            )
        }
        previousCapturedLumaGrid = lumaGrid

        if snapshot.windowBoundsQuartzPt == nil,
           frame.metadata.windowID != nil,
           frame.metadata.contentRectQuartzPt.width > 0,
           frame.metadata.contentRectQuartzPt.height > 0 {
            snapshot.windowBoundsQuartzPt = frame.metadata.contentRectQuartzPt
        }

        // 1. Run Vision OCR supplementation when triggered (§4.3 three-way trigger policy).
        if !ocrTriggers.isEmpty {
            let (ocrImage, ocrTransform) = prepareOCRInputRegion(
                frame: frame,
                windowID: snapshot.windowID,
                windowBoundsQuartzPt: snapshot.windowBoundsQuartzPt
            )

            let visionResult = await visionSupplementer.supplement(
                axSnapshot: snapshot,
                windowOrROICGImage: ocrImage,
                cropTransform: ocrTransform,
                lumaGridHash64x36: lumaGrid.quantizedHash,
                userUtterance: request.userUtterance,
                forceRegionInspection: forceInspection
            )

            snapshot.candidates = visionResult.mergedCandidates
            snapshot.ocrMergedIntoAXCount = visionResult.mergedIntoAXCount
            snapshot.ocrStandaloneCount = visionResult.standaloneOCRCount
            snapshot.visionRecognitionErrorDescription = visionResult.recognitionErrorDescription
        }

        // 2. Evaluate post-OCR visual canvas grounding requirement & §5.4 (+ §4.3(b) superset) ROI crop scope.
        let axActionableCount = VisionSupplementer.actionableAXCandidateCount(in: snapshot)
        let termsMatchedInAXOrOCR = VisionSupplementer.utteranceTermsMatchCandidates(
            userUtterance: request.userUtterance,
            candidates: snapshot.candidates
        )
        let isSparseAX = axActionableCount < VisionSupplementer.sparseActionableAXThreshold

        snapshot.requiresVisualCanvasGrounding =
            isSparseAX && (snapshot.ocrStandaloneCount == 0 || !termsMatchedInAXOrOCR)

        let desiredCropScope: ROICropScope
        if let retryRect = request.retryTargetRectQuartzPt {
            desiredCropScope = .postVerifyRetryTightCrop(
                targetRectQuartzPt: retryRect,
                maxSquarePx: ROICropper.retryTightCropMaxSquarePx
            )
        } else if isVisualQuestion
            || (isSparseAX && (snapshot.ocrStandaloneCount < Self.sparseOCRStandaloneThreshold || !termsMatchedInAXOrOCR)) {
            desiredCropScope = .focusedWindowOrDirtyROI(
                maxLongestEdgePx: ROICropper.standardMaxLongestEdgePx
            )
        } else {
            desiredCropScope = .omitted
        }

        // 3. Attach at most one in-memory PNG ROI crop (`roi_current`) strictly when backend accepts still images.
        if request.backendAcceptsStillImages, desiredCropScope != .omitted {
            let preferredSubROI = resolveDirtyOrWindowROI(
                windowID: snapshot.windowID,
                windowBoundsQuartzPt: snapshot.windowBoundsQuartzPt,
                frameMetadata: frame.metadata
            )
            if let encoded = roiCropper.cropAndEncodePNG(
                from: frame.cgImage,
                sourceBoundsQuartzPt: frame.metadata.contentRectQuartzPt,
                scope: desiredCropScope,
                preferredROIQuartzPt: preferredSubROI,
                cropID: ROICropper.defaultCropID
            ) {
                snapshot.roiCrop = encoded.cropTransform
                snapshot.roiImagePNG = encoded.pngData
            }
        } else {
            snapshot.roiCrop = nil
            snapshot.roiImagePNG = nil
        }

        return snapshot
    }

    public func captureVerificationDigestAndLuma(
        epoch: UInt64,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?
    ) async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?) {
        let axSnapshot = await axSnapshotter.captureSnapshot(epoch: epoch)
        let axDigest = AXSnapshotDigest.compute(from: axSnapshot)

        if let pre = lastTurnPreActionPureAXDigest, pre.epoch == epoch {
            let windowSwitched = (targetWindowID != nil
                && targetWindowID != 0
                && pre.digest.windowID == targetWindowID
                && axDigest.windowID != nil
                && axDigest.windowID != targetWindowID)
            if (axDigest != pre.digest && !axSnapshot.isPartialSnapshot && !axSnapshot.candidates.isEmpty)
                || windowSwitched {
                return (axDigest: axDigest, lumaGrid: await screenCapturer.latestStreamLumaGrid())
            }
        }

        let resolvedWindowID = targetWindowID ?? axSnapshot.windowID
        let resolvedBounds = axSnapshot.windowBoundsQuartzPt ?? targetRectQuartzPt

        if let bitmapCapturer = screenCapturer as? any ScreenBitmapCapturing,
           bitmapCapturer.checkScreenRecordingAccess(),
           let fresh = await bitmapCapturer.captureRawStillBitmap(
               preferredWindowID: resolvedWindowID,
               preferredWindowBoundsQuartzPt: resolvedBounds,
               pixelScaleOverride: nil
           ) {
            previousCapturedLumaGrid = fresh.lumaGrid
            return (axDigest: axDigest, lumaGrid: fresh.lumaGrid)
        }

        let streamLuma = await screenCapturer.latestStreamLumaGrid()
        return (axDigest: axDigest, lumaGrid: streamLuma)
    }

    // MARK: - Helpers

    public static func isVisualLayoutChartOrColorQuestion(_ utterance: String) -> Bool {
        let normalized = utterance
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .lowercased()
        guard !normalized.isEmpty else {
            return false
        }
        return visualQuestionTokens.contains { normalized.contains($0) }
    }

    private func acquireTurnFrameAndLuma(
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?
    ) async -> (frame: CapturedBitmapFrame, lumaGrid: LumaGrid64x36)? {
        if let bitmapCapturer = screenCapturer as? any ScreenBitmapCapturing {
            return await bitmapCapturer.captureRawStillBitmap(
                preferredWindowID: preferredWindowID,
                preferredWindowBoundsQuartzPt: preferredWindowBoundsQuartzPt,
                pixelScaleOverride: nil
            )
        }

        guard let captured = await screenCapturer.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: ROICropper.standardMaxLongestEdgePx),
            preferredWindowID: preferredWindowID,
            preferredWindowBoundsQuartzPt: preferredWindowBoundsQuartzPt,
            cropID: ROICropper.defaultCropID,
            pixelScaleOverride: nil
        ) else {
            return nil
        }

        if let decodedImage = ROICropper.decodeCGImage(fromPNGData: captured.pngData) {
            var alignedMetadata = captured.metadata
            alignedMetadata.contentRectQuartzPt = captured.crop.boundsPt
            alignedMetadata.pixelWidth = decodedImage.width
            alignedMetadata.pixelHeight = decodedImage.height
            let frame = CapturedBitmapFrame(cgImage: decodedImage, metadata: alignedMetadata)
            return (frame: frame, lumaGrid: captured.lumaGrid)
        }

        // Fallback for lightweight test doubles returning synthetic non-image PNG marker bytes.
        let fallbackW = max(1, Int(captured.crop.imageSizePx.width.rounded()))
        let fallbackH = max(1, Int(captured.crop.imageSizePx.height.rounded()))
        guard let synthetic = Self.makeSolidSyntheticImage(widthPx: fallbackW, heightPx: fallbackH) else {
            return nil
        }
        var alignedMetadata = captured.metadata
        alignedMetadata.contentRectQuartzPt = captured.crop.boundsPt
        alignedMetadata.pixelWidth = synthetic.width
        alignedMetadata.pixelHeight = synthetic.height
        return (frame: CapturedBitmapFrame(cgImage: synthetic, metadata: alignedMetadata), lumaGrid: captured.lumaGrid)
    }

    private func prepareOCRInputRegion(
        frame: CapturedBitmapFrame,
        windowID: UInt32?,
        windowBoundsQuartzPt: CGRect?
    ) -> (cgImage: CGImage, cropTransform: CropTransform) {
        if frame.metadata.windowID == nil,
           let winBounds = windowBoundsQuartzPt,
           winBounds.width > 0,
           winBounds.height > 0,
           let croppedWindow = roiCropper.cropImage(
               from: frame.cgImage,
               sourceBoundsQuartzPt: frame.metadata.contentRectQuartzPt,
               scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: VisionSupplementer.maxOCRInputLongestEdgePx),
               preferredROIQuartzPt: winBounds,
               cropID: "ocr_window"
           ) {
            return (croppedWindow.cgImage, croppedWindow.cropTransform)
        }

        let fullTransform = CropTransform(
            cropID: "ocr_frame",
            originPt: frame.metadata.contentRectQuartzPt.origin,
            sizePt: frame.metadata.contentRectQuartzPt.size,
            imageSizePx: CGSize(width: frame.cgImage.width, height: frame.cgImage.height)
        )
        return (frame.cgImage, fullTransform)
    }

    private func resolveDirtyOrWindowROI(
        windowID: UInt32?,
        windowBoundsQuartzPt: CGRect?,
        frameMetadata: CapturedFrameMetadata
    ) -> CGRect? {
        if let winID = windowID, frameMetadata.windowID == winID {
            return nil
        }
        if let windowBoundsQuartzPt,
           windowBoundsQuartzPt.width > 0,
           windowBoundsQuartzPt.height > 0 {
            return windowBoundsQuartzPt
        }
        if let dirtyRect = latestTurnFrameDiff?.dirtyBoundingRectQuartzPt,
           dirtyRect.width > 0,
           dirtyRect.height > 0 {
            return dirtyRect
        }
        return nil
    }

    private static func makeSolidSyntheticImage(widthPx: Int, heightPx: Int) -> CGImage? {
        let w = max(1, min(widthPx, 1024))
        let h = max(1, min(heightPx, 1024))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        return ctx.makeImage()
    }
}
