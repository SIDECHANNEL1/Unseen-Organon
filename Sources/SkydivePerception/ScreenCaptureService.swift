import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Dispatch
import Foundation
import ScreenCaptureKit
import SkydiveCore
import os

// MARK: - Captured Frame & Backend Seam Contracts

public struct CapturedBitmapFrame: Sendable {
    public let cgImage: CGImage
    public let metadata: CapturedFrameMetadata

    public init(cgImage: CGImage, metadata: CapturedFrameMetadata) {
        self.cgImage = cgImage
        self.metadata = metadata
    }
}

public enum ScreenCaptureError: Error, Sendable, Equatable {
    case permissionDenied
    case noShareableDisplay
    case targetWindowUnavailable(UInt32)
    case captureFailed(String)
}

public protocol ScreenCaptureBackendDriving: Sendable {
    func checkScreenRecordingPermission() -> Bool
    func startDisplayStream(
        queueDepth: Int,
        framesPerSecond: Int,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
    ) async throws
    func updateStreamExcludedWindows(_ excludedWindowIDs: Set<UInt32>, currentProcessPID: Int32) async
    func stopDisplayStream() async
    func captureStillImage(
        targetWindowID: UInt32?,
        targetDisplayID: UInt32?,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        pixelScaleOverride: Double?
    ) async throws -> CapturedBitmapFrame
}

// MARK: - Pure Filter & Self-Exclusion Planner (Offline Deterministic Test Surface)

public struct ShareableWindowDescriptor: Sendable, Equatable {
    public var windowID: UInt32
    public var owningPID: Int32?
    public var frameQuartzPt: CGRect
    public var windowLayer: Int
    public var isOnScreen: Bool

    public init(
        windowID: UInt32,
        owningPID: Int32?,
        frameQuartzPt: CGRect,
        windowLayer: Int = 0,
        isOnScreen: Bool = true
    ) {
        self.windowID = windowID
        self.owningPID = owningPID
        self.frameQuartzPt = frameQuartzPt
        self.windowLayer = windowLayer
        self.isOnScreen = isOnScreen
    }
}

public struct ShareableDisplayDescriptor: Sendable, Equatable {
    public var displayID: UInt32
    public var frameQuartzPt: CGRect
    public var backingScaleFactor: Double

    public init(
        displayID: UInt32,
        frameQuartzPt: CGRect,
        backingScaleFactor: Double = 2.0
    ) {
        self.displayID = displayID
        self.frameQuartzPt = frameQuartzPt
        self.backingScaleFactor = backingScaleFactor > 0 ? backingScaleFactor : 1.0
    }
}

public enum ResolvedCaptureFilterTarget: Sendable, Equatable {
    case displayExcludingWindows(
        displayID: UInt32,
        excludedWindowIDs: Set<UInt32>,
        contentRectQuartzPt: CGRect,
        pixelWidth: Int,
        pixelHeight: Int,
        effectiveScale: Double
    )
    case desktopIndependentWindow(
        windowID: UInt32,
        displayID: UInt32,
        excludedWindowIDs: Set<UInt32>,
        contentRectQuartzPt: CGRect,
        pixelWidth: Int,
        pixelHeight: Int,
        effectiveScale: Double
    )
}

public enum ScreenCaptureFilterPlanner {
    /// Computes the exact set of Skydive-owned window IDs (`owningPID == currentProcessPID` union
    /// `explicitExcludedWindowIDs`) excluded from display capture (`DESIGN.md` §4.1; `M2_PLAN.md` §3.2 #2).
    public static func resolveExcludedWindowIDs(
        windows: [ShareableWindowDescriptor],
        explicitExcludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32
    ) -> Set<UInt32> {
        var resolved = explicitExcludedWindowIDs
        for window in windows where window.owningPID == currentProcessPID {
            resolved.insert(window.windowID)
        }
        return resolved
    }

    public static func planStillCapture(
        displays: [ShareableDisplayDescriptor],
        windows: [ShareableWindowDescriptor],
        targetWindowID: UInt32?,
        targetDisplayID: UInt32?,
        explicitExcludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        pixelScaleOverride: Double?
    ) -> ResolvedCaptureFilterTarget? {
        guard !displays.isEmpty else {
            return nil
        }

        let excludedIDs = resolveExcludedWindowIDs(
            windows: windows,
            explicitExcludedWindowIDs: explicitExcludedWindowIDs,
            currentProcessPID: currentProcessPID
        )

        if let targetWindowID,
           !excludedIDs.contains(targetWindowID),
           let targetWindow = windows.first(where: {
               $0.windowID == targetWindowID
                   && $0.isOnScreen
                   && $0.frameQuartzPt.width > 0
                   && $0.frameQuartzPt.height > 0
           }) {
            let matchingDisplay = selectDisplay(
                displays: displays,
                targetDisplayID: targetDisplayID,
                preferredRectQuartzPt: targetWindow.frameQuartzPt
            ) ?? displays[0]

            let hasExternalOverflowingPopover = hasOverflowingPopupWindow(
                for: targetWindow,
                allWindows: windows,
                excludedWindowIDs: excludedIDs
            )

            if !hasExternalOverflowingPopover {
                let rawScale = pixelScaleOverride ?? matchingDisplay.backingScaleFactor
                let effectiveScale = rawScale > 0 ? rawScale : 1.0
                let pxW = max(1, Int((Double(targetWindow.frameQuartzPt.width) * effectiveScale).rounded()))
                let pxH = max(1, Int((Double(targetWindow.frameQuartzPt.height) * effectiveScale).rounded()))
                return .desktopIndependentWindow(
                    windowID: targetWindow.windowID,
                    displayID: matchingDisplay.displayID,
                    excludedWindowIDs: excludedIDs,
                    contentRectQuartzPt: targetWindow.frameQuartzPt,
                    pixelWidth: pxW,
                    pixelHeight: pxH,
                    effectiveScale: effectiveScale
                )
            }
        }

        guard let selectedDisplay = selectDisplay(
            displays: displays,
            targetDisplayID: targetDisplayID,
            preferredRectQuartzPt: nil
        ) else {
            return nil
        }

        let rawScale = pixelScaleOverride ?? selectedDisplay.backingScaleFactor
        let effectiveScale = rawScale > 0 ? rawScale : 1.0
        let pxW = max(1, Int((Double(selectedDisplay.frameQuartzPt.width) * effectiveScale).rounded()))
        let pxH = max(1, Int((Double(selectedDisplay.frameQuartzPt.height) * effectiveScale).rounded()))

        return .displayExcludingWindows(
            displayID: selectedDisplay.displayID,
            excludedWindowIDs: excludedIDs,
            contentRectQuartzPt: selectedDisplay.frameQuartzPt,
            pixelWidth: pxW,
            pixelHeight: pxH,
            effectiveScale: effectiveScale
        )
    }

    private static func hasOverflowingPopupWindow(
        for targetWindow: ShareableWindowDescriptor,
        allWindows: [ShareableWindowDescriptor],
        excludedWindowIDs: Set<UInt32>
    ) -> Bool {
        guard let ownerPID = targetWindow.owningPID else {
            return false
        }
        let paddedTargetBounds = targetWindow.frameQuartzPt.insetBy(dx: -1.0, dy: -1.0)
        return allWindows.contains { other in
            guard other.windowID != targetWindow.windowID,
                  other.isOnScreen,
                  !excludedWindowIDs.contains(other.windowID),
                  other.owningPID == ownerPID,
                  other.windowLayer > targetWindow.windowLayer,
                  other.frameQuartzPt.width > 0,
                  other.frameQuartzPt.height > 0 else {
                return false
            }
            return !paddedTargetBounds.contains(other.frameQuartzPt)
        }
    }

    private static func selectDisplay(
        displays: [ShareableDisplayDescriptor],
        targetDisplayID: UInt32?,
        preferredRectQuartzPt: CGRect?
    ) -> ShareableDisplayDescriptor? {
        if let targetDisplayID,
           let direct = displays.first(where: { $0.displayID == targetDisplayID }) {
            return direct
        }
        if let rect = preferredRectQuartzPt {
            var best: ShareableDisplayDescriptor?
            var bestArea: CGFloat = 0
            for candidate in displays {
                let inter = candidate.frameQuartzPt.intersection(rect)
                if !inter.isNull, inter.width > 0, inter.height > 0 {
                    let area = inter.width * inter.height
                    if area > bestArea {
                        bestArea = area
                        best = candidate
                    }
                }
            }
            if let best {
                return best
            }
        }
        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }
}

// MARK: - Zero-Retention SCStream Sample Buffer Validator & Luma Extractor

public final class ScreenCaptureStreamSampleProcessor: NSObject, SCStreamOutput, @unchecked Sendable {
    private struct MutableState: Sendable {
        var frameSequence: UInt64 = 0
        var lastAcceptedContinuousTicks: UInt64 = 0
        var lastAcceptedPresentationSeconds: Double = -.infinity
        var displayID: UInt32
        var backingScaleFactor: Double
        var contentRectQuartzPt: CGRect
        var excludedWindowIDs: Set<UInt32>
    }

    private let state: OSAllocatedUnfairLock<MutableState>
    private let frameDiffTracker: FrameDiffTracker
    private let clock: any PerceptionClock
    private let maxAcceptedAgeNanoseconds: UInt64
    private let onCompleteFrameLuma: @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void

    public init(
        displayID: UInt32,
        backingScaleFactor: Double,
        contentRectQuartzPt: CGRect,
        excludedWindowIDs: Set<UInt32>,
        frameDiffTracker: FrameDiffTracker = FrameDiffTracker(),
        clock: any PerceptionClock = SystemPerceptionClock(),
        maxAcceptedAgeNanoseconds: UInt64 = ScreenCaptureService.maxAcceptedFrameAgeNanoseconds,
        onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: MutableState(
                displayID: displayID,
                backingScaleFactor: backingScaleFactor > 0 ? backingScaleFactor : 1.0,
                contentRectQuartzPt: contentRectQuartzPt,
                excludedWindowIDs: excludedWindowIDs
            )
        )
        self.frameDiffTracker = frameDiffTracker
        self.clock = clock
        self.maxAcceptedAgeNanoseconds = maxAcceptedAgeNanoseconds
        self.onCompleteFrameLuma = onCompleteFrameLuma
        super.init()
    }

    public func updateExcludedWindowIDs(_ excludedWindowIDs: Set<UInt32>) {
        state.withLock { $0.excludedWindowIDs = excludedWindowIDs }
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        _ = processSampleBuffer(
            sampleBuffer,
            outputType: type,
            receivedAtContinuousTicks: clock.nowTicks()
        )
    }

    /// Processes a single `CMSampleBuffer`, enforcing `type == .screen`, `SCFrameStatus == .complete`,
    /// monotonic presentation timestamp / ticks, and `<= 750 ms` freshness, extracting only `LumaGrid64x36`
    /// directly from `CVPixelBuffer` without creating or retaining any `CGImage`.
    @discardableResult
    public func processSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        outputType: SCStreamOutputType = .screen,
        receivedAtContinuousTicks: UInt64? = nil,
        capturedAtContinuousTicksOverride: UInt64? = nil
    ) -> Bool {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else {
            return false
        }

        guard Self.extractFrameStatus(from: sampleBuffer) == .complete else {
            return false
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return false
        }

        let nowTicks = receivedAtContinuousTicks ?? clock.nowTicks()
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSeconds: Double? = pts.isNumeric ? CMTimeGetSeconds(pts) : nil

        let capturedTicks: UInt64
        if let overrideTicks = capturedAtContinuousTicksOverride {
            capturedTicks = overrideTicks
        } else if let ptsSec = ptsSeconds, ptsSec > 0 {
            let ptsNs = UInt64(max(0.0, (ptsSec * 1_000_000_000.0).rounded()))
            let converted = MonotonicTime.nanosecondsToTicks(ptsNs)
            // Use converted PTS ticks when expressed on the host mach_continuous_time clock;
            // otherwise fall back to `nowTicks` for relative-origin synthetic streams.
            capturedTicks = (converted <= nowTicks && MonotonicTime.elapsedNanoseconds(from: converted, to: nowTicks) <= 60_000_000_000)
                ? converted
                : nowTicks
        } else {
            capturedTicks = nowTicks
        }

        // Drop future-skewed or stale (> 750 ms) sample buffers.
        if nowTicks >= capturedTicks {
            let ageNs = MonotonicTime.elapsedNanoseconds(from: capturedTicks, to: nowTicks)
            if ageNs > maxAcceptedAgeNanoseconds {
                return false
            }
        }

        let pixelWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pixelHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard pixelWidth > 0, pixelHeight > 0 else {
            return false
        }

        let acceptedMeta: CapturedFrameMetadata? = state.withLock { current in
            if current.lastAcceptedContinuousTicks > 0,
               capturedTicks <= current.lastAcceptedContinuousTicks {
                return nil
            }
            if let ptsSec = ptsSeconds,
               current.lastAcceptedPresentationSeconds.isFinite,
               ptsSec <= current.lastAcceptedPresentationSeconds {
                return nil
            }

            current.frameSequence &+= 1
            current.lastAcceptedContinuousTicks = capturedTicks
            if let ptsSec = ptsSeconds {
                current.lastAcceptedPresentationSeconds = ptsSec
            }

            return CapturedFrameMetadata(
                frameSequence: current.frameSequence,
                displayID: current.displayID,
                windowID: nil,
                capturedAtContinuousTicks: capturedTicks,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                backingScaleFactor: current.backingScaleFactor,
                contentRectQuartzPt: current.contentRectQuartzPt,
                excludedWindowIDs: current.excludedWindowIDs
            )
        }

        guard let metadata = acceptedMeta,
              let lumaGrid = frameDiffTracker.computeLumaGrid(
                  from: pixelBuffer,
                  sourceBoundsQuartzPt: metadata.contentRectQuartzPt,
                  atContinuousTicks: metadata.capturedAtContinuousTicks
              ) else {
            return false
        }

        onCompleteFrameLuma(lumaGrid, metadata)
        return true
    }

    public static func extractFrameStatus(from sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachmentsCF = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) else {
            return nil
        }
        let nsArray = attachmentsCF as NSArray
        guard nsArray.count > 0,
              let dict = nsArray.object(at: 0) as? NSDictionary else {
            return nil
        }
        let rawStatusKey = SCStreamFrameInfo.status.rawValue
        if let number = dict.object(forKey: rawStatusKey) as? NSNumber {
            return SCFrameStatus(rawValue: number.intValue)
        }
        if let number = dict.object(forKey: SCStreamFrameInfo.status) as? NSNumber {
            return SCFrameStatus(rawValue: number.intValue)
        }
        return nil
    }
}

// MARK: - Live TCC-Safe ScreenCaptureKit Driver

public final class ScreenCaptureKitDriver: ScreenCaptureBackendDriving, Sendable {
    private struct ActiveStreamSession: @unchecked Sendable {
        let stream: SCStream
        let displayID: UInt32
        let sampleProcessor: ScreenCaptureStreamSampleProcessor
    }

    private struct DriverState: Sendable {
        var activeSession: ActiveStreamSession?
        var stillSequence: UInt64 = 0
        var streamGeneration: UInt64 = 0
    }

    private let state: OSAllocatedUnfairLock<DriverState>
    private let sampleHandlerQueue: DispatchQueue
    private let frameDiffTracker: FrameDiffTracker
    private let coordinateMapperProvider: @Sendable () -> CoordinateMapper
    private let clock: any PerceptionClock

    public init(
        frameDiffTracker: FrameDiffTracker = FrameDiffTracker(),
        coordinateMapperProvider: @escaping @Sendable () -> CoordinateMapper = { .liveFromCoreGraphics() },
        clock: any PerceptionClock = SystemPerceptionClock()
    ) {
        self.state = OSAllocatedUnfairLock(initialState: DriverState())
        self.sampleHandlerQueue = DispatchQueue(
            label: "app.skydive.perception.scstream-output",
            qos: .userInitiated
        )
        self.frameDiffTracker = frameDiffTracker
        self.coordinateMapperProvider = coordinateMapperProvider
        self.clock = clock
    }

    public func checkScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public func startDisplayStream(
        queueDepth: Int,
        framesPerSecond: Int,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
    ) async throws {
        // Hard zero-prompt TCC preflight: never invoke SCShareableContent unless granted.
        guard checkScreenRecordingPermission() else {
            let existing = state.withLock { current -> ActiveStreamSession? in
                current.streamGeneration &+= 1
                let active = current.activeSession
                current.activeSession = nil
                return active
            }
            if let existing {
                await Self.stopSession(existing)
            }
            throw ScreenCaptureError.permissionDenied
        }

        let (myStreamGen, priorSession) = state.withLock { current -> (UInt64, ActiveStreamSession?) in
            current.streamGeneration &+= 1
            let existing = current.activeSession
            current.activeSession = nil
            return (current.streamGeneration, existing)
        }
        if let priorSession {
            await Self.stopSession(priorSession)
        }
        guard state.withLock({ $0.streamGeneration == myStreamGen }) else {
            return
        }

        let clampedDepth = ScreenCaptureService.clampQueueDepth(queueDepth)
        let clampedFPS = max(1, framesPerSecond)
        let mapper = coordinateMapperProvider()
        let tracker = frameDiffTracker
        let currentClock = clock
        let outputQueue = sampleHandlerQueue
        let mainDisplayID = CGMainDisplayID()

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        guard state.withLock({ $0.streamGeneration == myStreamGen }) else {
            return
        }
        guard !content.displays.isEmpty else {
            throw ScreenCaptureError.noShareableDisplay
        }

        let targetDisplay = content.displays.first(where: { $0.displayID == mainDisplayID })
            ?? content.displays[0]

        let skydiveExcludedWindows = content.windows.filter { window in
            window.owningApplication?.processID == currentProcessPID
                || excludedWindowIDs.contains(window.windowID)
        }
        var allExcludedIDs = excludedWindowIDs
        for win in skydiveExcludedWindows {
            allExcludedIDs.insert(win.windowID)
        }

        let displayDesc = mapper.display(withID: targetDisplay.displayID)
        let scale = displayDesc?.backingScaleFactor ?? 2.0
        let contentRectPt = displayDesc?.quartzFramePt ?? targetDisplay.frame
        let pxWidth = displayDesc?.pixelWidth
            ?? max(1, Int((Double(contentRectPt.width) * scale).rounded()))
        let pxHeight = displayDesc?.pixelHeight
            ?? max(1, Int((Double(contentRectPt.height) * scale).rounded()))

        let filter = SCContentFilter(
            display: targetDisplay,
            excludingWindows: skydiveExcludedWindows
        )

        let config = SCStreamConfiguration()
        config.width = max(1, pxWidth)
        config.height = max(1, pxHeight)
        config.queueDepth = clampedDepth
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clampedFPS))
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let guardedOnCompleteFrameLuma: @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void = { [weak self] lumaGrid, metadata in
            guard let self,
                  self.state.withLock({ $0.streamGeneration == myStreamGen }) else {
                return
            }
            onCompleteFrameLuma(lumaGrid, metadata)
        }
        let processor = ScreenCaptureStreamSampleProcessor(
            displayID: targetDisplay.displayID,
            backingScaleFactor: scale,
            contentRectQuartzPt: contentRectPt,
            excludedWindowIDs: allExcludedIDs,
            frameDiffTracker: tracker,
            clock: currentClock,
            onCompleteFrameLuma: guardedOnCompleteFrameLuma
        )

        let scStream = SCStream(filter: filter, configuration: config, delegate: nil)
        try scStream.addStreamOutput(
            processor,
            type: .screen,
            sampleHandlerQueue: outputQueue
        )

        let session = ActiveStreamSession(
            stream: scStream,
            displayID: targetDisplay.displayID,
            sampleProcessor: processor
        )
        try await scStream.startCapture()

        let sessionToStop: ActiveStreamSession? = state.withLock { current in
            guard current.streamGeneration == myStreamGen else {
                // Stale start: do NOT publish or touch current.activeSession; stop ONLY this stale session.
                return session
            }
            let superseded = current.activeSession
            current.activeSession = session
            return superseded
        }
        if let sessionToStop {
            await Self.stopSession(sessionToStop)
        }
    }

    public func updateStreamExcludedWindows(
        _ excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32
    ) async {
        guard checkScreenRecordingPermission() else {
            return
        }
        guard let active = state.withLock({ $0.activeSession }) else {
            return
        }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        ),
        let targetDisplay = content.displays.first(where: { $0.displayID == active.displayID })
            ?? content.displays.first else {
            return
        }

        let skydiveExcludedWindows = content.windows.filter { window in
            window.owningApplication?.processID == currentProcessPID
                || excludedWindowIDs.contains(window.windowID)
        }
        var allExcludedIDs = excludedWindowIDs
        for win in skydiveExcludedWindows {
            allExcludedIDs.insert(win.windowID)
        }
        active.sampleProcessor.updateExcludedWindowIDs(allExcludedIDs)

        let updatedFilter = SCContentFilter(
            display: targetDisplay,
            excludingWindows: skydiveExcludedWindows
        )
        try? await active.stream.updateContentFilter(updatedFilter)
    }

    public func stopDisplayStream() async {
        let existing = state.withLock { current -> ActiveStreamSession? in
            current.streamGeneration &+= 1
            let active = current.activeSession
            current.activeSession = nil
            return active
        }
        guard let existing else {
            return
        }
        await Self.stopSession(existing)
    }

    public func captureStillImage(
        targetWindowID: UInt32?,
        targetDisplayID: UInt32?,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        pixelScaleOverride: Double?
    ) async throws -> CapturedBitmapFrame {
        guard checkScreenRecordingPermission() else {
            throw ScreenCaptureError.permissionDenied
        }

        let mapper = coordinateMapperProvider()
        let capturedTicks = clock.nowTicks()
        let sequence = state.withLock { current -> UInt64 in
            current.stillSequence &+= 1
            return current.stillSequence
        }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        guard !content.displays.isEmpty else {
            throw ScreenCaptureError.noShareableDisplay
        }

        let displayDescriptors: [ShareableDisplayDescriptor] = content.displays.map { scDisplay in
            let mapped = mapper.display(withID: scDisplay.displayID)
            let scale = mapped?.backingScaleFactor ?? 2.0
            let frame = mapped?.quartzFramePt ?? scDisplay.frame
            return ShareableDisplayDescriptor(
                displayID: scDisplay.displayID,
                frameQuartzPt: frame,
                backingScaleFactor: scale
            )
        }

        let windowDescriptors: [ShareableWindowDescriptor] = content.windows.map { scWin in
            ShareableWindowDescriptor(
                windowID: scWin.windowID,
                owningPID: scWin.owningApplication?.processID,
                frameQuartzPt: scWin.frame,
                windowLayer: scWin.windowLayer,
                isOnScreen: scWin.isOnScreen
            )
        }

        guard let plan = ScreenCaptureFilterPlanner.planStillCapture(
            displays: displayDescriptors,
            windows: windowDescriptors,
            targetWindowID: targetWindowID,
            targetDisplayID: targetDisplayID,
            explicitExcludedWindowIDs: excludedWindowIDs,
            currentProcessPID: currentProcessPID,
            pixelScaleOverride: pixelScaleOverride
        ) else {
            throw ScreenCaptureError.noShareableDisplay
        }

        let filter: SCContentFilter
        let config = SCStreamConfiguration()
        config.queueDepth = ScreenCaptureService.defaultQueueDepth
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = true

        let metadata: CapturedFrameMetadata

        switch plan {
        case .desktopIndependentWindow(
            let winID,
            let dispID,
            let resolvedExcluded,
            let contentRect,
            let pxWidth,
            let pxHeight,
            let effectiveScale
        ):
            guard let scWin = content.windows.first(where: { $0.windowID == winID }) else {
                throw ScreenCaptureError.targetWindowUnavailable(winID)
            }
            Self.configureSingleWindowShadowExclusion(on: config)
            filter = SCContentFilter(desktopIndependentWindow: scWin)
            config.width = pxWidth
            config.height = pxHeight
            metadata = CapturedFrameMetadata(
                frameSequence: sequence,
                displayID: dispID,
                windowID: winID,
                capturedAtContinuousTicks: capturedTicks,
                pixelWidth: pxWidth,
                pixelHeight: pxHeight,
                backingScaleFactor: effectiveScale,
                contentRectQuartzPt: contentRect,
                excludedWindowIDs: resolvedExcluded
            )

        case .displayExcludingWindows(
            let dispID,
            let resolvedExcluded,
            let contentRect,
            let pxWidth,
            let pxHeight,
            let effectiveScale
        ):
            guard let scDisplay = content.displays.first(where: { $0.displayID == dispID })
                ?? content.displays.first else {
                throw ScreenCaptureError.noShareableDisplay
            }
            let excludedSCWindows = content.windows.filter { win in
                win.owningApplication?.processID == currentProcessPID
                    || resolvedExcluded.contains(win.windowID)
            }
            filter = SCContentFilter(
                display: scDisplay,
                excludingWindows: excludedSCWindows
            )
            config.width = pxWidth
            config.height = pxHeight
            metadata = CapturedFrameMetadata(
                frameSequence: sequence,
                displayID: scDisplay.displayID,
                windowID: nil,
                capturedAtContinuousTicks: capturedTicks,
                pixelWidth: pxWidth,
                pixelHeight: pxHeight,
                backingScaleFactor: effectiveScale,
                contentRectQuartzPt: contentRect,
                excludedWindowIDs: resolvedExcluded
            )
        }

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
        var updatedMetadata = metadata
        updatedMetadata.pixelWidth = cgImage.width
        updatedMetadata.pixelHeight = cgImage.height
        let rawFrame = CapturedBitmapFrame(
            cgImage: cgImage,
            metadata: updatedMetadata
        )
        return ScreenCaptureService.stripSingleWindowShadowPaddingIfPresent(rawFrame)
    }

    private static func configureSingleWindowShadowExclusion(on configuration: SCStreamConfiguration) {
        for selectorName in ["setIgnoreShadowsSingleWindow:", "setIgnoresShadowsSingleWindow:"] {
            let selector = NSSelectorFromString(selectorName)
            if configuration.responds(to: selector), let imp = configuration.method(for: selector) {
                typealias BoolSetter = @convention(c) (AnyObject, Selector, Bool) -> Void
                let setter = unsafeBitCast(imp, to: BoolSetter.self)
                setter(configuration, selector, true)
                return
            }
        }
    }

    private static func stopSession(_ session: ActiveStreamSession) async {
        try? await session.stream.stopCapture()
    }
}

// MARK: - Internal Raw-Bitmap Extension Seam for MultimodalPerceptionService

protocol ScreenBitmapCapturing: ScreenCapturing {
    func checkScreenRecordingAccess() -> Bool
    func captureRawStillBitmap(
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?,
        pixelScaleOverride: Double?
    ) async -> (frame: CapturedBitmapFrame, lumaGrid: LumaGrid64x36)?
}

// MARK: - ScreenCaptureService Actor

public actor ScreenCaptureService: ScreenCapturing, ScreenBitmapCapturing {
    /// Configured to DESIGN.md §4.1 `queueDepth = 3`, clamped to ScreenCaptureKit's valid `3...8` window.
    public static let defaultQueueDepth: Int = 3
    public static let minClampedQueueDepth: Int = 3
    public static let maxClampedQueueDepth: Int = 8
    public static let activeStreamFPS: Int = 2
    public static let maxAcceptedFrameAgeNanoseconds: UInt64 = 750_000_000 // 750 ms

    public static func clampQueueDepth(_ requested: Int) -> Int {
        min(maxClampedQueueDepth, max(minClampedQueueDepth, requested))
    }

    /// Strips macOS single-window drop-shadow padding from a `desktopIndependentWindow` still frame
    /// whenever the captured `CGImage` exceeds `round(contentRectQuartzPt.size * backingScaleFactor)`.
    ///
    /// Preserves unpadded or downscaled frames untouched in O(1), while cropping shadow-padded single-window
    /// captures (both asymmetric translucent WindowServer shadows and symmetric padded bitmaps) to the exact
    /// `contentRectQuartzPt` pixel grid so `imageDimsPx`, `roiCrop.boundsPt`, `normalizedRect`, and `roiPoint`
    /// share one authoritative coordinate space.
    public static func stripSingleWindowShadowPaddingIfPresent(
        _ frame: CapturedBitmapFrame
    ) -> CapturedBitmapFrame {
        guard frame.metadata.windowID != nil else {
            return frame
        }
        let contentRect = frame.metadata.contentRectQuartzPt
        guard !contentRect.isNull,
              !contentRect.isInfinite,
              contentRect.origin.x.isFinite,
              contentRect.origin.y.isFinite,
              contentRect.size.width.isFinite,
              contentRect.size.height.isFinite,
              contentRect.size.width > 0,
              contentRect.size.height > 0 else {
            return frame
        }

        let scale = frame.metadata.backingScaleFactor > 0 ? frame.metadata.backingScaleFactor : 1.0
        let expectedW = max(1, Int((Double(contentRect.size.width) * scale).rounded()))
        let expectedH = max(1, Int((Double(contentRect.size.height) * scale).rounded()))

        let actualW = frame.cgImage.width
        let actualH = frame.cgImage.height

        guard actualW >= expectedW,
              actualH >= expectedH,
              (actualW > expectedW || actualH > expectedH) else {
            return frame
        }

        let cropOrigin = locateUnpaddedWindowPixelOrigin(
            in: frame.cgImage,
            actualWidthPx: actualW,
            actualHeightPx: actualH,
            expectedWidthPx: expectedW,
            expectedHeightPx: expectedH
        )
        let cropRect = CGRect(
            x: cropOrigin.x,
            y: cropOrigin.y,
            width: expectedW,
            height: expectedH
        )
        guard let croppedImage = frame.cgImage.cropping(to: cropRect) else {
            return frame
        }

        var updatedMetadata = frame.metadata
        updatedMetadata.pixelWidth = croppedImage.width
        updatedMetadata.pixelHeight = croppedImage.height
        return CapturedBitmapFrame(
            cgImage: croppedImage,
            metadata: updatedMetadata
        )
    }

    private static func locateUnpaddedWindowPixelOrigin(
        in cgImage: CGImage,
        actualWidthPx: Int,
        actualHeightPx: Int,
        expectedWidthPx: Int,
        expectedHeightPx: Int
    ) -> (x: Int, y: Int) {
        let centeredX = max(0, (actualWidthPx - expectedWidthPx) / 2)
        let centeredY = max(0, (actualHeightPx - expectedHeightPx) / 2)

        guard actualWidthPx >= 8, actualHeightPx >= 8 else {
            return (centeredX, centeredY)
        }

        let bytesPerRow = actualWidthPx * 4
        var rgba = [UInt8](repeating: 0, count: actualHeightPx * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let rendered = rgba.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: actualWidthPx,
                      height: actualHeightPx,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: actualWidthPx, height: actualHeightPx))
            return true
        }
        guard rendered else {
            return (centeredX, centeredY)
        }

        let midXStart = max(0, Int((Double(actualWidthPx) * 0.35).rounded(.down)))
        let midXEnd = min(actualWidthPx - 1, max(midXStart, Int((Double(actualWidthPx) * 0.65).rounded(.up))))
        let midYStart = max(0, Int((Double(actualHeightPx) * 0.35).rounded(.down)))
        let midYEnd = min(actualHeightPx - 1, max(midYStart, Int((Double(actualHeightPx) * 0.65).rounded(.up))))

        let opaqueAlphaThreshold: UInt8 = 248

        func rowIsOpaque(_ y: Int) -> Bool {
            let spanCount = midXEnd - midXStart + 1
            var opaqueCount = 0
            let rowBase = y * actualWidthPx
            for x in midXStart...midXEnd where rgba[(rowBase + x) * 4 + 3] >= opaqueAlphaThreshold {
                opaqueCount += 1
            }
            return opaqueCount * 2 > spanCount
        }

        func columnIsOpaque(_ x: Int) -> Bool {
            let spanCount = midYEnd - midYStart + 1
            var opaqueCount = 0
            for y in midYStart...midYEnd where rgba[(y * actualWidthPx + x) * 4 + 3] >= opaqueAlphaThreshold {
                opaqueCount += 1
            }
            return opaqueCount * 2 > spanCount
        }

        let hasTranslucentHorizontalBorder = !columnIsOpaque(0) || !columnIsOpaque(actualWidthPx - 1)
        let hasTranslucentVerticalBorder = !rowIsOpaque(0) || !rowIsOpaque(actualHeightPx - 1)

        var resolvedX = centeredX
        if actualWidthPx > expectedWidthPx, hasTranslucentHorizontalBorder {
            var leftX: Int?
            for x in 0..<actualWidthPx where columnIsOpaque(x) {
                leftX = x
                break
            }
            var rightX: Int?
            for x in stride(from: actualWidthPx - 1, through: 0, by: -1) where columnIsOpaque(x) {
                rightX = x
                break
            }
            if let lx = leftX, let rx = rightX, lx <= rx {
                let opaqueSpanW = rx - lx + 1
                if abs(opaqueSpanW - expectedWidthPx) <= 4 {
                    resolvedX = min(
                        max(0, lx + (opaqueSpanW - expectedWidthPx) / 2),
                        actualWidthPx - expectedWidthPx
                    )
                }
            }
        }

        var resolvedY = centeredY
        if actualHeightPx > expectedHeightPx, hasTranslucentVerticalBorder {
            var topY: Int?
            for y in 0..<actualHeightPx where rowIsOpaque(y) {
                topY = y
                break
            }
            var bottomY: Int?
            for y in stride(from: actualHeightPx - 1, through: 0, by: -1) where rowIsOpaque(y) {
                bottomY = y
                break
            }
            if let ty = topY, let by = bottomY, ty <= by {
                let opaqueSpanH = by - ty + 1
                if abs(opaqueSpanH - expectedHeightPx) <= 4 {
                    resolvedY = min(
                        max(0, ty + (opaqueSpanH - expectedHeightPx) / 2),
                        actualHeightPx - expectedHeightPx
                    )
                }
            }
        }

        return (resolvedX, resolvedY)
    }

    public let queueDepth: Int
    public let transientStillCaptureRetryDelay: Duration
    private let driver: any ScreenCaptureBackendDriving
    private let excludedWindowBox: ExcludedWindowBox
    private let frameDiffTracker: FrameDiffTracker
    private let coordinateMapperProvider: @Sendable () -> CoordinateMapper
    private let roiCropper: ROICropper
    private let clock: any PerceptionClock
    private let currentProcessPID: Int32

    private var samplingMode: CaptureStreamSamplingMode = .inactiveZeroFPS
    private var desiredSamplingMode: CaptureStreamSamplingMode = .inactiveZeroFPS
    private var isStreamRunning: Bool = false
    private var inFlightStreamStartCount: Int = 0
    private var activeStreamOwnerGeneration: UInt64 = 0
    private var modeTransitionGeneration: UInt64 = 0
    private var lastAcceptedFrameTicks: UInt64 = 0
    private var processedStreamCallbackCount: UInt64 = 0
    private var latestStreamMetadata: CapturedFrameMetadata?
    /// Retains ONLY the 2,304-byte 64x36 luma grid from 2 fps stream callbacks (zero full-res CGImage retention).
    private var latestLuma: LumaGrid64x36?

    public init(
        queueDepth: Int = ScreenCaptureService.defaultQueueDepth,
        excludedWindowBox: ExcludedWindowBox = ExcludedWindowBox(),
        frameDiffTracker: FrameDiffTracker = FrameDiffTracker(),
        coordinateMapperProvider: @escaping @Sendable () -> CoordinateMapper = { .liveFromCoreGraphics() },
        driver: (any ScreenCaptureBackendDriving)? = nil,
        roiCropper: ROICropper = ROICropper(),
        clock: any PerceptionClock = SystemPerceptionClock(),
        currentProcessPID: Int32 = Darwin.getpid(),
        transientStillCaptureRetryDelay: Duration = .milliseconds(30)
    ) {
        self.queueDepth = Self.clampQueueDepth(queueDepth)
        self.transientStillCaptureRetryDelay = transientStillCaptureRetryDelay
        self.excludedWindowBox = excludedWindowBox
        self.frameDiffTracker = frameDiffTracker
        self.coordinateMapperProvider = coordinateMapperProvider
        self.roiCropper = roiCropper
        self.clock = clock
        self.currentProcessPID = currentProcessPID
        self.driver = driver ?? ScreenCaptureKitDriver(
            frameDiffTracker: frameDiffTracker,
            coordinateMapperProvider: coordinateMapperProvider,
            clock: clock
        )
    }

    public nonisolated func checkScreenRecordingAccess() -> Bool {
        driver.checkScreenRecordingPermission()
    }

    public func currentSamplingMode() async -> CaptureStreamSamplingMode {
        samplingMode
    }

    public func latestStreamLumaGrid() async -> LumaGrid64x36? {
        latestLuma
    }

    public func latestStreamFrameMetadata() -> CapturedFrameMetadata? {
        latestStreamMetadata
    }

    internal func processedStreamCallbackCountForTesting() -> UInt64 {
        processedStreamCallbackCount
    }

    public func updateForSessionState(_ sessionState: SessionState) async {
        await setSamplingMode(CaptureStreamSamplingMode.resolve(for: sessionState))
    }

    public func syncExcludedWindows() async {
        guard isStreamRunning, samplingMode == .activeTwoFPS else {
            return
        }
        await driver.updateStreamExcludedWindows(
            excludedWindowBox.read(),
            currentProcessPID: currentProcessPID
        )
    }

    public func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {
        desiredSamplingMode = mode
        modeTransitionGeneration &+= 1
        let transitionID = modeTransitionGeneration

        switch mode {
        case .inactiveZeroFPS:
            activeStreamOwnerGeneration &+= 1
            samplingMode = .inactiveZeroFPS
            if isStreamRunning || inFlightStreamStartCount > 0 {
                isStreamRunning = false
                await driver.stopDisplayStream()
            }

        case .activeTwoFPS:
            // TCC-safe fail-closed preflight: never touch ScreenCaptureKit when Screen Recording is denied.
            guard driver.checkScreenRecordingPermission() else {
                desiredSamplingMode = .inactiveZeroFPS
                activeStreamOwnerGeneration &+= 1
                samplingMode = .inactiveZeroFPS
                if isStreamRunning || inFlightStreamStartCount > 0 {
                    isStreamRunning = false
                    await driver.stopDisplayStream()
                }
                return
            }

            if isStreamRunning, samplingMode == .activeTwoFPS {
                await driver.updateStreamExcludedWindows(
                    excludedWindowBox.read(),
                    currentProcessPID: currentProcessPID
                )
                return
            }

            let excludedSnapshot = excludedWindowBox.read()
            let pid = currentProcessPID
            let depth = queueDepth

            activeStreamOwnerGeneration &+= 1
            let ownerGen = activeStreamOwnerGeneration
            inFlightStreamStartCount += 1
            defer { inFlightStreamStartCount -= 1 }
            do {
                try await driver.startDisplayStream(
                    queueDepth: depth,
                    framesPerSecond: Self.activeStreamFPS,
                    excludedWindowIDs: excludedSnapshot,
                    currentProcessPID: pid
                ) { [weak self] lumaGrid, metadata in
                    guard let self else { return }
                    Task {
                        await self.ingestStreamFrameLuma(
                            lumaGrid,
                            metadata: metadata,
                            streamOwnerGeneration: ownerGen
                        )
                    }
                }

                if modeTransitionGeneration != transitionID || desiredSamplingMode == .inactiveZeroFPS {
                    if desiredSamplingMode == .inactiveZeroFPS {
                        isStreamRunning = false
                        samplingMode = .inactiveZeroFPS
                        await driver.stopDisplayStream()
                    }
                    return
                }
                isStreamRunning = true
                samplingMode = .activeTwoFPS
            } catch {
                guard modeTransitionGeneration == transitionID else {
                    return
                }
                isStreamRunning = false
                samplingMode = .inactiveZeroFPS
            }
        }
    }

    public func captureROIPNG(
        scope: ROICropScope,
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?,
        cropID: String,
        pixelScaleOverride: Double?
    ) async -> (crop: CropTransform, pngData: Data, lumaGrid: LumaGrid64x36, metadata: CapturedFrameMetadata)? {
        guard scope != .omitted else {
            return nil
        }

        guard let (frame, lumaGrid) = await captureRawStillBitmap(
            preferredWindowID: preferredWindowID,
            preferredWindowBoundsQuartzPt: preferredWindowBoundsQuartzPt,
            pixelScaleOverride: pixelScaleOverride
        ) else {
            return nil
        }

        // If the backend already captured the desktopIndependentWindow directly (`frame.metadata.windowID == preferredWindowID`),
        // `frame.metadata.contentRectQuartzPt` IS that window's bounds; otherwise pass `preferredWindowBoundsQuartzPt`
        // so display captures crop down to the preferred window/ROI.
        let subROIForCropper: CGRect?
        if let preferredWin = preferredWindowID, frame.metadata.windowID == preferredWin {
            subROIForCropper = nil
        } else {
            subROIForCropper = preferredWindowBoundsQuartzPt
        }

        guard let encoded = roiCropper.cropAndEncodePNG(
            from: frame.cgImage,
            sourceBoundsQuartzPt: frame.metadata.contentRectQuartzPt,
            scope: scope,
            preferredROIQuartzPt: subROIForCropper,
            cropID: cropID
        ) else {
            return nil
        }

        return (
            crop: encoded.cropTransform,
            pngData: encoded.pngData,
            lumaGrid: lumaGrid,
            metadata: frame.metadata
        )
    }

    public func captureRawStillBitmap(
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?,
        pixelScaleOverride: Double?
    ) async -> (frame: CapturedBitmapFrame, lumaGrid: LumaGrid64x36)? {
        guard driver.checkScreenRecordingPermission() else {
            return nil
        }

        let excludedIDs = excludedWindowBox.read()
        let mapper = coordinateMapperProvider()
        let targetDisplayID: UInt32?
        if let windowBounds = preferredWindowBoundsQuartzPt,
           windowBounds.width > 0, windowBounds.height > 0 {
            targetDisplayID = mapper.display(forQuartzRect: windowBounds)?.displayID
        } else {
            targetDisplayID = nil
        }

        var captured: CapturedBitmapFrame
        do {
            captured = try await driver.captureStillImage(
                targetWindowID: preferredWindowID,
                targetDisplayID: targetDisplayID,
                excludedWindowIDs: excludedIDs,
                currentProcessPID: currentProcessPID,
                pixelScaleOverride: pixelScaleOverride
            )
        } catch ScreenCaptureError.permissionDenied {
            return nil
        } catch {
            guard driver.checkScreenRecordingPermission(), !Task.isCancelled else {
                return nil
            }
            if transientStillCaptureRetryDelay > .zero {
                try? await Task.sleep(for: transientStillCaptureRetryDelay)
            }
            guard driver.checkScreenRecordingPermission(), !Task.isCancelled else {
                return nil
            }
            let retryExcludedIDs = excludedWindowBox.read()
            do {
                captured = try await driver.captureStillImage(
                    targetWindowID: preferredWindowID,
                    targetDisplayID: targetDisplayID,
                    excludedWindowIDs: retryExcludedIDs,
                    currentProcessPID: currentProcessPID,
                    pixelScaleOverride: pixelScaleOverride
                )
            } catch {
                return nil
            }
        }

        let finalExcludedIDs = excludedWindowBox.read()
        captured = Self.stripSingleWindowShadowPaddingIfPresent(captured)
        if !finalExcludedIDs.isSubset(of: captured.metadata.excludedWindowIDs) {
            var enrichedMeta = captured.metadata
            enrichedMeta.excludedWindowIDs.formUnion(finalExcludedIDs)
            captured = CapturedBitmapFrame(cgImage: captured.cgImage, metadata: enrichedMeta)
        }
        let lumaGrid = frameDiffTracker.computeLumaGrid(
            from: captured.cgImage,
            sourceBoundsQuartzPt: captured.metadata.contentRectQuartzPt,
            atContinuousTicks: captured.metadata.capturedAtContinuousTicks
        )
        return (captured, lumaGrid)
    }

    private func ingestStreamFrameLuma(
        _ lumaGrid: LumaGrid64x36,
        metadata: CapturedFrameMetadata,
        streamOwnerGeneration: UInt64
    ) {
        defer { processedStreamCallbackCount &+= 1 }
        guard samplingMode == .activeTwoFPS,
              streamOwnerGeneration == activeStreamOwnerGeneration else {
            return
        }

        // Enforce strict monotonic timestamps across stream callbacks.
        if lastAcceptedFrameTicks > 0,
           metadata.capturedAtContinuousTicks <= lastAcceptedFrameTicks {
            return
        }

        // Enforce <= 750 ms maximum accepted frame age.
        let nowTicks = clock.nowTicks()
        if nowTicks >= metadata.capturedAtContinuousTicks {
            let ageNs = MonotonicTime.elapsedNanoseconds(
                from: metadata.capturedAtContinuousTicks,
                to: nowTicks
            )
            if ageNs > Self.maxAcceptedFrameAgeNanoseconds {
                return
            }
        }

        lastAcceptedFrameTicks = metadata.capturedAtContinuousTicks
        latestLuma = lumaGrid
        latestStreamMetadata = metadata
    }
}
