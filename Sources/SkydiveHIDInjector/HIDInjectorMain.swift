import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// MARK: - Monotonic Continuous Clock Helpers

private enum InjectorClock {
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t(numer: 0, denom: 0)
        _ = mach_timebase_info(&info)
        return (UInt64(max(info.numer, 1)), UInt64(max(info.denom, 1)))
    }()

    static func nowTicks() -> UInt64 {
        Darwin.mach_continuous_time()
    }

    static func ticksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let (numer, denom) = timebase
        if numer == denom {
            return ticks
        }
        let product = ticks.multipliedFullWidth(by: numer)
        if product.high >= denom {
            return UInt64.max
        }
        return denom.dividingFullWidth(product).quotient
    }

    static func nanosecondsToTicks(_ nanoseconds: UInt64) -> UInt64 {
        let (numer, denom) = timebase
        if numer == denom {
            return nanoseconds
        }
        let product = nanoseconds.multipliedFullWidth(by: denom)
        if product.high >= numer {
            return UInt64.max
        }
        return numer.dividingFullWidth(product).quotient
    }

    static func elapsedMilliseconds(from startTicks: UInt64, to endTicks: UInt64) -> Double {
        guard endTicks >= startTicks else {
            return 0.0
        }
        return Double(ticksToNanoseconds(endTicks - startTicks)) / 1_000_000.0
    }

    static func sleepMilliseconds(_ milliseconds: Double) {
        guard milliseconds > 0 else {
            return
        }
        let durationNs = UInt64((milliseconds * 1_000_000.0).rounded())
        sleepUntilTicks(nowTicks() &+ nanosecondsToTicks(durationNs))
    }

    private static let strictTimerQueue = DispatchQueue(
        label: "app.skydive.hid-injector.strict-clock",
        qos: .userInteractive,
        attributes: .concurrent
    )
    private static let maxBoundedSleepNanoseconds: UInt64 = 5_000_000_000
    private static let spinThresholdNanoseconds: UInt64 = 750_000
    private static let spinHeadroomNanoseconds: UInt64 = 500_000

    static func prewarmStrictTimerQueue() {
        waitStrictNanosecondsBounded(500_000)
    }

    static func sleepUntilTicks(_ targetTicks: UInt64) {
        let initialNow = nowTicks()
        if initialNow >= targetTicks {
            return
        }
        let maxTicks = initialNow &+ nanosecondsToTicks(maxBoundedSleepNanoseconds)
        let boundedTargetTicks = min(targetTicks, maxTicks)

        while true {
            let current = nowTicks()
            if current >= boundedTargetTicks {
                return
            }
            let remainingNs = ticksToNanoseconds(boundedTargetTicks - current)
            if remainingNs > spinThresholdNanoseconds {
                // Strict zero-leeway dispatch timer avoids XNU BSD nanosleep coalescing in headless helpers.
                let timerWaitNs = min(remainingNs - spinHeadroomNanoseconds, maxBoundedSleepNanoseconds)
                waitStrictNanosecondsBounded(timerWaitNs)
            } else {
                Darwin.sched_yield()
            }
        }
    }

    private static func waitStrictNanosecondsBounded(_ nanoseconds: UInt64) {
        guard nanoseconds > 0 else {
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: strictTimerQueue)
        let clampedNs = Int(min(nanoseconds, maxBoundedSleepNanoseconds))
        timer.schedule(
            deadline: .now() + .nanoseconds(clampedNs),
            repeating: .never,
            leeway: .nanoseconds(0)
        )
        timer.setEventHandler {
            semaphore.signal()
        }
        timer.resume()
        _ = semaphore.wait(timeout: .now() + .nanoseconds(clampedNs + 250_000_000))
        timer.cancel()
    }
}

// MARK: - Serializable Report Models

private struct QuartzPointDTO: Codable, Equatable {
    var x: Double
    var y: Double

    init(_ point: CGPoint) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }
}

private struct QuartzRectDTO: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }
}

private struct PreflightReport: Codable {
    var mode: String = "preflight"
    var pid: Int32
    var accessibilityTrusted: Bool
    var postEventAccess: Bool
    var listenEventAccess: Bool
    var hidEventSourceAvailable: Bool
    var readyForInjection: Bool
    var eventSourceUserData: Int64
    var checkedAtContinuousTicks: UInt64
}

private struct DragInjectionReport: Codable {
    var mode: String = "drag"
    var pid: Int32
    var dryRun: Bool
    var eventSourceUserData: Int64
    var startQuartzPt: QuartzPointDTO
    var endQuartzPt: QuartzPointDTO
    var distancePt: Double
    var steps: Int
    var firstEventContinuousTicks: UInt64
    var threshold24PtContinuousTicks: UInt64?
    var triggerContinuousTicks: UInt64
    var completedContinuousTicks: UInt64
}

private struct ConvergingHUDStopReport: Codable {
    var mode: String = "converging-hud-stop"
    var pid: Int32
    var dryRun: Bool
    var eventSourceUserData: Int64
    var startQuartzPt: QuartzPointDTO
    var stopQuartzPt: QuartzPointDTO
    var hudRectQuartzPt: QuartzRectDTO?
    var distancePt: Double
    var steps: Int
    var monotonicConvergenceVerified: Bool
    var motionStartedContinuousTicks: UInt64
    var threshold24PtContinuousTicks: UInt64?
    var enteredHUDContinuousTicks: UInt64
    var stopClickDownContinuousTicks: UInt64
    var triggerContinuousTicks: UInt64
    var completedContinuousTicks: UInt64
}

private struct EscDoubleInjectionReport: Codable {
    var mode: String = "esc-double"
    var pid: Int32
    var dryRun: Bool
    var eventSourceUserData: Int64
    var requestedSpacingMs: Double
    var actualSpacingMs: Double
    var esc1DownContinuousTicks: UInt64
    var esc1UpContinuousTicks: UInt64
    var esc2DownContinuousTicks: UInt64
    var triggerContinuousTicks: UInt64
    var completedContinuousTicks: UInt64
}

private struct MoveAndClickInjectionReport: Codable {
    var mode: String = "move-and-click"
    var pid: Int32
    var dryRun: Bool
    var eventSourceUserData: Int64
    var startQuartzPt: QuartzPointDTO
    var targetQuartzPt: QuartzPointDTO
    var distancePt: Double
    var steps: Int
    var travelMs: Double
    var dwellMs: Double
    var motionStartedContinuousTicks: UInt64
    var arrivedAtTargetContinuousTicks: UInt64
    var clickDownContinuousTicks: UInt64
    var triggerContinuousTicks: UInt64
    var completedContinuousTicks: UInt64
}

// MARK: - CLI Parsing

private enum InjectorError: Error, CustomStringConvertible {
    case usageError(String)
    case preflightDenied(PreflightReport)
    case eventCreationFailed(String)
    case nonMonotonicTrajectory(String)

    var description: String {
        switch self {
        case .usageError(let msg):
            return msg
        case .preflightDenied:
            return "TCC preflight denied: grant Accessibility (PostEvent) access to SkydiveHIDInjector in System Settings > Privacy & Security."
        case .eventCreationFailed(let msg):
            return "Failed to construct non-nonce CGEvent: \(msg)"
        case .nonMonotonicTrajectory(let msg):
            return "Invalid converging HUD trajectory: \(msg)"
        }
    }

    var exitCode: Int32 {
        switch self {
        case .usageError, .nonMonotonicTrajectory:
            return 64
        case .preflightDenied:
            return 2
        case .eventCreationFailed:
            return 70
        }
    }
}

private struct ScheduleTiming {
    var afterTicks: UInt64?
    var waitStdinTicks: Bool = false
    var offsetMs: Double = 0.0
    var delayMs: Double = 0.0

    /// Waits until the requested monotonic trigger instant.
    /// Returns `false` when `--wait-stdin-ticks` observes clean EOF before receiving a tick line.
    func waitIfRequested() throws -> Bool {
        if waitStdinTicks {
            InjectorClock.prewarmStrictTimerQueue()
            HIDInjectorMain.writeAllFD(STDOUT_FILENO, Data("READY\n".utf8))
            switch HIDInjectorMain.readLineFromFDBounded(STDIN_FILENO, timeoutMs: 5_000) {
            case .eof:
                return false
            case .timedOut:
                throw InjectorError.usageError("Timed out waiting for trigger ticks on --wait-stdin-ticks")
            case .line(let rawLine):
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    return false
                }
                guard let stdinTicks = UInt64(trimmed) else {
                    throw InjectorError.usageError("Invalid UInt64 tick value '\(trimmed)' read on --wait-stdin-ticks")
                }
                let offsetNs = UInt64(max(0.0, (offsetMs * 1_000_000.0).rounded()))
                let targetTicks = stdinTicks &+ InjectorClock.nanosecondsToTicks(offsetNs)
                InjectorClock.sleepUntilTicks(targetTicks)
            }
        } else if let afterTicks {
            let offsetNs = UInt64(max(0.0, (offsetMs * 1_000_000.0).rounded()))
            let targetTicks = afterTicks &+ InjectorClock.nanosecondsToTicks(offsetNs)
            InjectorClock.sleepUntilTicks(targetTicks)
        }
        if delayMs > 0 {
            InjectorClock.sleepMilliseconds(delayMs)
        }
        return true
    }
}

private enum InjectorCommand {
    case help
    case preflight
    case drag(
        startPt: CGPoint?,
        endPt: CGPoint?,
        deltaX: Double,
        deltaY: Double,
        steps: Int,
        durationMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    )
    case convergingHUDStop(
        startPt: CGPoint?,
        stopPt: CGPoint,
        hudRect: CGRect?,
        steps: Int,
        travelMs: Double,
        dwellMs: Double,
        holdMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    )
    case escDouble(
        spacingMs: Double,
        holdMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    )
    case moveAndClick(
        startPt: CGPoint?,
        targetPt: CGPoint,
        steps: Int,
        travelMs: Double,
        dwellMs: Double,
        holdMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    )
}

// MARK: - Low-Level Non-Nonce HID Emitter

private struct NonNonceHIDEmitter {
    static let escapeKeyCode: CGKeyCode = 53 // kVK_Escape (0x35)

    let dryRun: Bool
    private let source: CGEventSource?

    init(dryRun: Bool) throws {
        self.dryRun = dryRun
        if dryRun {
            self.source = nil
        } else {
            guard let createdSource = CGEventSource(stateID: .hidSystemState) else {
                throw InjectorError.eventCreationFailed("CGEventSource(.hidSystemState) returned nil")
            }
            createdSource.userData = 0
            self.source = createdSource
        }
    }

    static func currentCursorQuartzPoint() -> CGPoint {
        CGEvent(source: nil)?.location ?? CGPoint(x: 320.0, y: 360.0)
    }

    /// Pre-warms this PID's SkyLight WindowServer PostEvent Mach connection before printing `"READY\n"`
    /// (while the parent session is `.stopped` / `isActing == false`) so the first scheduled post after
    /// `t_step2_click` incurs `< 0.5 ms` jitter instead of `40–85 ms` cold SkyLight connection setup.
    func warmUpWindowServerConnection() throws {
        if dryRun {
            return
        }
        let stationaryPt = Self.currentCursorQuartzPoint()
        _ = try postMouseEvent(type: .mouseMoved, point: stationaryPt)
    }

    @discardableResult
    func postMouseEvent(
        type: CGEventType,
        point: CGPoint,
        button: CGMouseButton = .left,
        clickState: Int64 = 0
    ) throws -> UInt64 {
        if dryRun {
            return InjectorClock.nowTicks()
        }
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            throw InjectorError.eventCreationFailed("CGEvent(mouseType: \(type.rawValue)) returned nil")
        }
        event.setIntegerValueField(.eventSourceUserData, value: 0)
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        guard event.getIntegerValueField(.eventSourceUserData) == 0 else {
            throw InjectorError.eventCreationFailed("eventSourceUserData failed zero-nonce invariant")
        }
        let postedTicks = InjectorClock.nowTicks()
        event.post(tap: .cghidEventTap)
        return postedTicks
    }

    @discardableResult
    func postEscapeKeyEvent(keyDown: Bool) throws -> UInt64 {
        if dryRun {
            return InjectorClock.nowTicks()
        }
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: Self.escapeKeyCode,
            keyDown: keyDown
        ) else {
            throw InjectorError.eventCreationFailed("CGEvent(virtualKey: 53, keyDown: \(keyDown)) returned nil")
        }
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: 0)
        guard event.getIntegerValueField(.eventSourceUserData) == 0 else {
            throw InjectorError.eventCreationFailed("eventSourceUserData failed zero-nonce invariant")
        }
        let postedTicks = InjectorClock.nowTicks()
        event.post(tap: .cghidEventTap)
        return postedTicks
    }

    /// Ensures asynchronous `SLPSPostEventRecordTo` Mach packets queued via `CGEvent.post(tap: .cghidEventTap)`
    /// are drained by `WindowServer` before `Darwin.exit(0)` tears down this process's SkyLight client port.
    func flushWindowServerPostQueue() {
        if dryRun {
            return
        }
        _ = CGEvent(source: nil)?.location
        _ = CGEventSource.buttonState(.hidSystemState, button: .left)
        InjectorClock.sleepMilliseconds(25.0)
    }
}

// MARK: - Entry Point

@main
enum HIDInjectorMain {
    nonisolated(unsafe) private static var activeLatencyActivity: NSObjectProtocol?

    static func main() {
        _ = Darwin.pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        unblockInheritedTerminationSignals()
        activeLatencyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "SkydiveHIDInjector deterministic T4 HID timing"
        )
        do {
            let command = try parseArguments(Array(CommandLine.arguments.dropFirst()))
            switch command {
            case .help:
                writeStdout(usageText + "\n")
                Darwin.exit(0)

            case .preflight:
                let report = runPreflight()
                try writeJSONLine(report)
                if !report.readyForInjection {
                    writeStderr(InjectorError.preflightDenied(report).description + "\n")
                    Darwin.exit(2)
                }
                Darwin.exit(0)

            case .drag(let startOpt, let endOpt, let deltaX, let deltaY, let steps, let durationMs, let timing, let dryRun):
                if !dryRun {
                    try requirePreflightReady()
                }
                if let report = try executeDrag(
                    startOpt: startOpt,
                    endOpt: endOpt,
                    deltaX: deltaX,
                    deltaY: deltaY,
                    steps: steps,
                    durationMs: durationMs,
                    timing: timing,
                    dryRun: dryRun
                ) {
                    try writeJSONLine(report)
                }
                Darwin.exit(0)

            case .convergingHUDStop(let startOpt, let stopPt, let hudRect, let steps, let travelMs, let dwellMs, let holdMs, let timing, let dryRun):
                if !dryRun {
                    try requirePreflightReady()
                }
                if let report = try executeConvergingHUDStop(
                    startOpt: startOpt,
                    stopPt: stopPt,
                    hudRect: hudRect,
                    steps: steps,
                    travelMs: travelMs,
                    dwellMs: dwellMs,
                    holdMs: holdMs,
                    timing: timing,
                    dryRun: dryRun
                ) {
                    try writeJSONLine(report)
                }
                Darwin.exit(0)

            case .escDouble(let spacingMs, let holdMs, let timing, let dryRun):
                if !dryRun {
                    try requirePreflightReady()
                }
                if let report = try executeEscDouble(
                    spacingMs: spacingMs,
                    holdMs: holdMs,
                    timing: timing,
                    dryRun: dryRun
                ) {
                    try writeJSONLine(report)
                }
                Darwin.exit(0)

            case .moveAndClick(let startOpt, let targetPt, let steps, let travelMs, let dwellMs, let holdMs, let timing, let dryRun):
                if !dryRun {
                    try requirePreflightReady()
                }
                if let report = try executeMoveAndClick(
                    startOpt: startOpt,
                    targetPt: targetPt,
                    steps: steps,
                    travelMs: travelMs,
                    dwellMs: dwellMs,
                    holdMs: holdMs,
                    timing: timing,
                    dryRun: dryRun
                ) {
                    try writeJSONLine(report)
                }
                Darwin.exit(0)
            }
        } catch let injectorError as InjectorError {
            writeStderr("SkydiveHIDInjector error: \(injectorError.description)\n")
            Darwin.exit(injectorError.exitCode)
        } catch {
            writeStderr("SkydiveHIDInjector unexpected error: \(error.localizedDescription)\n")
            Darwin.exit(1)
        }
    }

    // MARK: - Preflight & Execution Modes

    private static func runPreflight() -> PreflightReport {
        let ticks = InjectorClock.nowTicks()
        let axTrusted = AXIsProcessTrusted()
        let postAccess = CGPreflightPostEventAccess()
        let listenAccess = CGPreflightListenEventAccess()
        let hidSource = CGEventSource(stateID: .hidSystemState)
        hidSource?.userData = 0
        let hidAvailable = (hidSource != nil)
        let ready = (postAccess || axTrusted) && hidAvailable

        return PreflightReport(
            pid: Darwin.getpid(),
            accessibilityTrusted: axTrusted,
            postEventAccess: postAccess,
            listenEventAccess: listenAccess,
            hidEventSourceAvailable: hidAvailable,
            readyForInjection: ready,
            eventSourceUserData: 0,
            checkedAtContinuousTicks: ticks
        )
    }

    private static func requirePreflightReady() throws {
        let report = runPreflight()
        if !report.readyForInjection {
            throw InjectorError.preflightDenied(report)
        }
    }

    /// T4a: Non-nonce `40 pt` physical drag takeover at `.cghidEventTap` (`eventSourceUserData == 0`).
    private static func executeDrag(
        startOpt: CGPoint?,
        endOpt: CGPoint?,
        deltaX: Double,
        deltaY: Double,
        steps: Int,
        durationMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    ) throws -> DragInjectionReport? {
        let clampedSteps = max(2, steps)
        let emitter = try NonNonceHIDEmitter(dryRun: dryRun)
        if timing.waitStdinTicks {
            try emitter.warmUpWindowServerConnection()
        }
        guard try timing.waitIfRequested() else {
            return nil
        }

        let startPt = startOpt ?? NonNonceHIDEmitter.currentCursorQuartzPoint()
        let endPt = endOpt ?? CGPoint(x: startPt.x + CGFloat(deltaX), y: startPt.y + CGFloat(deltaY))
        let totalDistance = hypot(Double(endPt.x - startPt.x), Double(endPt.y - startPt.y))

        _ = try emitter.postMouseEvent(type: .mouseMoved, point: startPt)
        let downTicks = try emitter.postMouseEvent(
            type: .leftMouseDown,
            point: startPt,
            button: .left,
            clickState: 1
        )

        let totalDurationNs = max(0.0, durationMs) * 1_000_000.0
        var threshold24Ticks: UInt64?

        for step in 1...clampedSteps {
            if totalDurationNs > 0 {
                let stepOffsetNs = UInt64(((totalDurationNs * Double(step)) / Double(clampedSteps)).rounded())
                let targetStepTicks = downTicks &+ InjectorClock.nanosecondsToTicks(stepOffsetNs)
                InjectorClock.sleepUntilTicks(targetStepTicks)
            }
            let fraction = CGFloat(step) / CGFloat(clampedSteps)
            let currentPt = CGPoint(
                x: startPt.x + (endPt.x - startPt.x) * fraction,
                y: startPt.y + (endPt.y - startPt.y) * fraction
            )
            let dragTicks = try emitter.postMouseEvent(
                type: .leftMouseDragged,
                point: currentPt,
                button: .left,
                clickState: 1
            )
            let disp = hypot(Double(currentPt.x - startPt.x), Double(currentPt.y - startPt.y))
            if threshold24Ticks == nil && disp >= 24.0 {
                threshold24Ticks = dragTicks
            }
        }

        let upTicks = try emitter.postMouseEvent(
            type: .leftMouseUp,
            point: endPt,
            button: .left,
            clickState: 1
        )
        emitter.flushWindowServerPostQueue()

        return DragInjectionReport(
            pid: Darwin.getpid(),
            dryRun: dryRun,
            eventSourceUserData: 0,
            startQuartzPt: QuartzPointDTO(startPt),
            endQuartzPt: QuartzPointDTO(endPt),
            distancePt: totalDistance,
            steps: clampedSteps,
            firstEventContinuousTicks: downTicks,
            threshold24PtContinuousTicks: threshold24Ticks,
            triggerContinuousTicks: downTicks,
            completedContinuousTicks: upTicks
        )
    }

    /// T4b: Monotonically converging global top-left Quartz motion into `SkydiveHUDPanel` + `Stop` click.
    private static func executeConvergingHUDStop(
        startOpt: CGPoint?,
        stopPt: CGPoint,
        hudRect: CGRect?,
        steps: Int,
        travelMs: Double,
        dwellMs: Double,
        holdMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    ) throws -> ConvergingHUDStopReport? {
        if let hudRect, !hudRect.contains(stopPt) {
            throw InjectorError.nonMonotonicTrajectory(
                "Target Stop point (\(stopPt.x), \(stopPt.y)) lies outside provided HUD Quartz rect \(hudRect)"
            )
        }

        let clampedSteps = max(4, steps)
        let precomputedTrajectory: (startPt: CGPoint, totalDistance: Double, waypoints: [CGPoint])?
        if let explicitStart = startOpt {
            precomputedTrajectory = try buildVerifiedConvergingTrajectory(
                rawStartPt: explicitStart,
                stopPt: stopPt,
                hudRect: hudRect,
                clampedSteps: clampedSteps
            )
        } else {
            precomputedTrajectory = nil
        }

        // Enforce DESIGN.md §4.9 / §8.2 T4b travel & stall limits (< 1.5 s travel, < 180 ms per-step stall).
        let effectiveTravelMs = min(max(8.0, travelMs), 1_200.0)
        let boundedTotalTravelMs = min(effectiveTravelMs, Double(clampedSteps) * 120.0)
        let totalTravelNs = boundedTotalTravelMs * 1_000_000.0

        let emitter = try NonNonceHIDEmitter(dryRun: dryRun)
        if timing.waitStdinTicks {
            try emitter.warmUpWindowServerConnection()
        }
        guard try timing.waitIfRequested() else {
            return nil
        }

        let trajectory: (startPt: CGPoint, totalDistance: Double, waypoints: [CGPoint])
        if let precomputedTrajectory {
            trajectory = precomputedTrajectory
        } else {
            trajectory = try buildVerifiedConvergingTrajectory(
                rawStartPt: NonNonceHIDEmitter.currentCursorQuartzPoint(),
                stopPt: stopPt,
                hudRect: hudRect,
                clampedSteps: clampedSteps
            )
        }

        let startPt = trajectory.startPt
        let totalDistance = trajectory.totalDistance
        let waypoints = trajectory.waypoints

        let motionStartTicks = try emitter.postMouseEvent(type: .mouseMoved, point: startPt)
        var threshold24Ticks: UInt64?
        var enteredHUDTicks: UInt64?

        if let hudRect, hudRect.contains(startPt) {
            enteredHUDTicks = motionStartTicks
        }

        let waypointCount = max(1, waypoints.count)
        for (idx, pt) in waypoints.enumerated() {
            if totalTravelNs > 0 {
                let stepNumber = idx + 1
                let stepOffsetNs = UInt64(((totalTravelNs * Double(stepNumber)) / Double(waypointCount)).rounded())
                let targetStepTicks = motionStartTicks &+ InjectorClock.nanosecondsToTicks(stepOffsetNs)
                InjectorClock.sleepUntilTicks(targetStepTicks)
            }
            let moveTicks = try emitter.postMouseEvent(type: .mouseMoved, point: pt)
            let disp = hypot(Double(pt.x - startPt.x), Double(pt.y - startPt.y))
            if threshold24Ticks == nil && disp >= 24.0 {
                threshold24Ticks = moveTicks
            }
            if enteredHUDTicks == nil {
                if let hudRect {
                    if hudRect.contains(pt) {
                        enteredHUDTicks = moveTicks
                    }
                } else if pt == stopPt {
                    enteredHUDTicks = moveTicks
                }
            }
        }

        if dwellMs > 0 {
            let effectiveDwellMs = min(dwellMs, 80.0)
            if effectiveDwellMs >= 12.0 {
                InjectorClock.sleepMilliseconds(effectiveDwellMs * 0.5)
                _ = try emitter.postMouseEvent(type: .mouseMoved, point: stopPt)
                InjectorClock.sleepMilliseconds(effectiveDwellMs * 0.5)
                _ = try emitter.postMouseEvent(type: .mouseMoved, point: stopPt)
            } else {
                InjectorClock.sleepMilliseconds(effectiveDwellMs)
            }
        }

        let clickDownTicks = try emitter.postMouseEvent(
            type: .leftMouseDown,
            point: stopPt,
            button: .left,
            clickState: 1
        )
        let pressHoldMs = min(max(4.0, holdMs), 80.0)
        InjectorClock.sleepMilliseconds(pressHoldMs)
        let clickUpTicks = try emitter.postMouseEvent(
            type: .leftMouseUp,
            point: stopPt,
            button: .left,
            clickState: 1
        )
        emitter.flushWindowServerPostQueue()

        return ConvergingHUDStopReport(
            pid: Darwin.getpid(),
            dryRun: dryRun,
            eventSourceUserData: 0,
            startQuartzPt: QuartzPointDTO(startPt),
            stopQuartzPt: QuartzPointDTO(stopPt),
            hudRectQuartzPt: hudRect.map(QuartzRectDTO.init),
            distancePt: totalDistance,
            steps: clampedSteps,
            monotonicConvergenceVerified: true,
            motionStartedContinuousTicks: motionStartTicks,
            threshold24PtContinuousTicks: threshold24Ticks,
            enteredHUDContinuousTicks: enteredHUDTicks ?? clickDownTicks,
            stopClickDownContinuousTicks: clickDownTicks,
            triggerContinuousTicks: clickDownTicks,
            completedContinuousTicks: clickUpTicks
        )
    }

    private static func buildVerifiedConvergingTrajectory(
        rawStartPt: CGPoint,
        stopPt: CGPoint,
        hudRect: CGRect?,
        clampedSteps: Int
    ) throws -> (startPt: CGPoint, totalDistance: Double, waypoints: [CGPoint]) {
        var startPt = rawStartPt
        if hypot(Double(stopPt.x - startPt.x), Double(stopPt.y - startPt.y)) < 32.0 {
            // Ensure >= 24 pt displacement so AbortController's motor-freeze threshold is exercised.
            startPt = CGPoint(x: stopPt.x, y: stopPt.y + 180.0)
        }

        let totalDistance = hypot(Double(stopPt.x - startPt.x), Double(stopPt.y - startPt.y))
        var waypoints: [CGPoint] = []
        waypoints.reserveCapacity(clampedSteps)
        var previousTargetDist = totalDistance
        var previousRectDist = hudRect.map { distanceFromPoint(startPt, toRect: $0) } ?? totalDistance

        for step in 1...clampedSteps {
            let fraction = CGFloat(step) / CGFloat(clampedSteps)
            let pt = CGPoint(
                x: startPt.x + (stopPt.x - startPt.x) * fraction,
                y: startPt.y + (stopPt.y - startPt.y) * fraction
            )
            let targetDist = hypot(Double(stopPt.x - pt.x), Double(stopPt.y - pt.y))
            if targetDist > previousTargetDist + 1e-6 {
                throw InjectorError.nonMonotonicTrajectory("Distance to Stop point increased at step \(step)")
            }
            previousTargetDist = targetDist

            if let hudRect {
                let rectDist = distanceFromPoint(pt, toRect: hudRect)
                if rectDist > previousRectDist + 1e-6 {
                    throw InjectorError.nonMonotonicTrajectory("Distance to HUD rect increased at step \(step)")
                }
                previousRectDist = rectDist
            }
            waypoints.append(pt)
        }

        return (startPt, totalDistance, waypoints)
    }

    /// T4c: Non-nonce `Esc×2` at `400 ms` spacing (`Esc` #1 stays `.acting`; `Esc` #2 is `t_trigger` for `M5a`).
    private static func executeEscDouble(
        spacingMs: Double,
        holdMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    ) throws -> EscDoubleInjectionReport? {
        let clampedSpacingMs = max(10.0, spacingMs)
        let clampedHoldMs = min(max(1.0, holdMs), max(1.0, clampedSpacingMs * 0.5))

        let emitter = try NonNonceHIDEmitter(dryRun: dryRun)
        if timing.waitStdinTicks {
            try emitter.warmUpWindowServerConnection()
        }
        guard try timing.waitIfRequested() else {
            return nil
        }

        let esc1DownTicks = try emitter.postEscapeKeyEvent(keyDown: true)
        InjectorClock.sleepMilliseconds(clampedHoldMs)
        let esc1UpTicks = try emitter.postEscapeKeyEvent(keyDown: false)

        let spacingNs = UInt64((clampedSpacingMs * 1_000_000.0).rounded())
        let targetEsc2Ticks = esc1DownTicks &+ InjectorClock.nanosecondsToTicks(spacingNs)
        InjectorClock.sleepUntilTicks(targetEsc2Ticks)

        let esc2DownTicks = try emitter.postEscapeKeyEvent(keyDown: true)
        InjectorClock.sleepMilliseconds(clampedHoldMs)
        let esc2UpTicks = try emitter.postEscapeKeyEvent(keyDown: false)
        emitter.flushWindowServerPostQueue()

        let measuredSpacingMs = InjectorClock.elapsedMilliseconds(
            from: esc1DownTicks,
            to: esc2DownTicks
        )

        return EscDoubleInjectionReport(
            pid: Darwin.getpid(),
            dryRun: dryRun,
            eventSourceUserData: 0,
            requestedSpacingMs: clampedSpacingMs,
            actualSpacingMs: measuredSpacingMs,
            esc1DownContinuousTicks: esc1DownTicks,
            esc1UpContinuousTicks: esc1UpTicks,
            esc2DownContinuousTicks: esc2DownTicks,
            triggerContinuousTicks: esc2DownTicks,
            completedContinuousTicks: esc2UpTicks
        )
    }

    /// T3 Trial B: Non-nonce pointer travel + hover dwell + click into `24x24 pt` `SkydiveOverlayDismissPanel`
    /// (`eventSourceUserData == 0`) so local `NSTrackingArea` latches `isHovered == true` without stealing key focus.
    private static func executeMoveAndClick(
        startOpt: CGPoint?,
        targetPt: CGPoint,
        steps: Int,
        travelMs: Double,
        dwellMs: Double,
        holdMs: Double,
        timing: ScheduleTiming,
        dryRun: Bool
    ) throws -> MoveAndClickInjectionReport? {
        let clampedSteps = max(1, steps)
        let effectiveTravelMs = min(max(0.0, travelMs), 2_000.0)
        let effectiveDwellMs = min(max(0.0, dwellMs), 500.0)
        let pressHoldMs = min(max(4.0, holdMs), 120.0)
        let totalTravelNs = effectiveTravelMs * 1_000_000.0

        let emitter = try NonNonceHIDEmitter(dryRun: dryRun)
        if timing.waitStdinTicks {
            try emitter.warmUpWindowServerConnection()
        }
        guard try timing.waitIfRequested() else {
            return nil
        }

        let startPt = startOpt ?? NonNonceHIDEmitter.currentCursorQuartzPoint()
        let totalDistance = hypot(Double(targetPt.x - startPt.x), Double(targetPt.y - startPt.y))

        let motionStartTicks = try emitter.postMouseEvent(type: .mouseMoved, point: startPt)
        var arrivedTicks = motionStartTicks

        for step in 1...clampedSteps {
            if totalTravelNs > 0 {
                let stepOffsetNs = UInt64(((totalTravelNs * Double(step)) / Double(clampedSteps)).rounded())
                let targetStepTicks = motionStartTicks &+ InjectorClock.nanosecondsToTicks(stepOffsetNs)
                InjectorClock.sleepUntilTicks(targetStepTicks)
            }
            let fraction = CGFloat(step) / CGFloat(clampedSteps)
            let waypoint = (step == clampedSteps)
                ? targetPt
                : CGPoint(
                    x: startPt.x + (targetPt.x - startPt.x) * fraction,
                    y: startPt.y + (targetPt.y - startPt.y) * fraction
                )
            arrivedTicks = try emitter.postMouseEvent(type: .mouseMoved, point: waypoint)
        }

        if effectiveDwellMs > 0 {
            if effectiveDwellMs >= 12.0 {
                InjectorClock.sleepMilliseconds(effectiveDwellMs * 0.5)
                _ = try emitter.postMouseEvent(type: .mouseMoved, point: targetPt)
                InjectorClock.sleepMilliseconds(effectiveDwellMs * 0.5)
                arrivedTicks = try emitter.postMouseEvent(type: .mouseMoved, point: targetPt)
            } else {
                InjectorClock.sleepMilliseconds(effectiveDwellMs)
                arrivedTicks = try emitter.postMouseEvent(type: .mouseMoved, point: targetPt)
            }
        }

        let clickDownTicks = try emitter.postMouseEvent(
            type: .leftMouseDown,
            point: targetPt,
            button: .left,
            clickState: 1
        )
        InjectorClock.sleepMilliseconds(pressHoldMs)
        let clickUpTicks = try emitter.postMouseEvent(
            type: .leftMouseUp,
            point: targetPt,
            button: .left,
            clickState: 1
        )
        emitter.flushWindowServerPostQueue()

        return MoveAndClickInjectionReport(
            pid: Darwin.getpid(),
            dryRun: dryRun,
            eventSourceUserData: 0,
            startQuartzPt: QuartzPointDTO(startPt),
            targetQuartzPt: QuartzPointDTO(targetPt),
            distancePt: totalDistance,
            steps: clampedSteps,
            travelMs: effectiveTravelMs,
            dwellMs: effectiveDwellMs,
            motionStartedContinuousTicks: motionStartTicks,
            arrivedAtTargetContinuousTicks: arrivedTicks,
            clickDownContinuousTicks: clickDownTicks,
            triggerContinuousTicks: clickDownTicks,
            completedContinuousTicks: clickUpTicks
        )
    }

    private static func distanceFromPoint(_ point: CGPoint, toRect rect: CGRect) -> Double {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0
        }

        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0
        }

        return hypot(Double(dx), Double(dy))
    }

    // MARK: - Argument Parser

    private static func parseArguments(_ args: [String]) throws -> InjectorCommand {
        if args.isEmpty || args.contains("--help") || args.contains("-h") {
            return .help
        }

        var index = 0
        var modeToken: String?

        if !args[0].hasPrefix("-") {
            modeToken = args[0]
            index = 1
        }

        var fromX: Double?
        var fromY: Double?
        var toX: Double?
        var toY: Double?
        var stopX: Double?
        var stopY: Double?
        var deltaX: Double = 40.0
        var deltaY: Double = 0.0
        var hudRect: CGRect?
        var hudX: Double?
        var hudY: Double?
        var hudW: Double?
        var hudH: Double?
        var steps: Int?
        var durationMs: Double = 32.0
        var travelMs: Double?
        var dwellMs: Double = 24.0
        var spacingMs: Double = 400.0
        var holdMs: Double?
        var timing = ScheduleTiming()
        var dryRun = false

        func nextValue(for flag: String) throws -> String {
            index += 1
            guard index < args.count else {
                throw InjectorError.usageError("Missing value after \(flag)")
            }
            return args[index]
        }

        func parseDouble(for flag: String) throws -> Double {
            let raw = try nextValue(for: flag)
            guard let val = Double(raw), val.isFinite else {
                throw InjectorError.usageError("Invalid numeric value '\(raw)' for \(flag)")
            }
            return val
        }

        func parseInt(for flag: String) throws -> Int {
            let raw = try nextValue(for: flag)
            guard let val = Int(raw) else {
                throw InjectorError.usageError("Invalid integer value '\(raw)' for \(flag)")
            }
            return val
        }

        func parseUInt64(for flag: String) throws -> UInt64 {
            let raw = try nextValue(for: flag)
            guard let val = UInt64(raw) else {
                throw InjectorError.usageError("Invalid UInt64 tick value '\(raw)' for \(flag)")
            }
            return val
        }

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--preflight":
                modeToken = "preflight"
            case "--drag":
                modeToken = "drag"
            case "--converging-hud-stop":
                modeToken = "converging-hud-stop"
            case "--esc-double":
                modeToken = "esc-double"
            case "--move-and-click":
                modeToken = "move-and-click"
            case "--mode":
                modeToken = try nextValue(for: arg)
            case "--dry-run":
                dryRun = true
            case "--from-x":
                fromX = try parseDouble(for: arg)
            case "--from-y":
                fromY = try parseDouble(for: arg)
            case "--start", "--from":
                let pair = try parsePointPair(try nextValue(for: arg), flag: arg)
                fromX = pair.x
                fromY = pair.y
            case "--to-x":
                toX = try parseDouble(for: arg)
            case "--to-y":
                toY = try parseDouble(for: arg)
            case "--end", "--to":
                let pair = try parsePointPair(try nextValue(for: arg), flag: arg)
                toX = pair.x
                toY = pair.y
            case "--stop-x":
                stopX = try parseDouble(for: arg)
            case "--stop-y":
                stopY = try parseDouble(for: arg)
            case "--stop":
                let pair = try parsePointPair(try nextValue(for: arg), flag: arg)
                stopX = pair.x
                stopY = pair.y
            case "--delta-x":
                deltaX = try parseDouble(for: arg)
            case "--delta-y":
                deltaY = try parseDouble(for: arg)
            case "--hud-rect":
                hudRect = try parseRectQuad(try nextValue(for: arg), flag: arg)
            case "--hud-x":
                hudX = try parseDouble(for: arg)
            case "--hud-y":
                hudY = try parseDouble(for: arg)
            case "--hud-width", "--hud-w":
                hudW = try parseDouble(for: arg)
            case "--hud-height", "--hud-h":
                hudH = try parseDouble(for: arg)
            case "--steps":
                steps = try parseInt(for: arg)
            case "--duration-ms":
                durationMs = try parseDouble(for: arg)
            case "--travel-ms":
                travelMs = try parseDouble(for: arg)
            case "--dwell-ms":
                dwellMs = try parseDouble(for: arg)
            case "--spacing-ms":
                spacingMs = try parseDouble(for: arg)
            case "--hold-ms":
                holdMs = try parseDouble(for: arg)
            case "--delay-ms":
                timing.delayMs = try parseDouble(for: arg)
            case "--after-ticks":
                timing.afterTicks = try parseUInt64(for: arg)
            case "--wait-stdin-ticks":
                timing.waitStdinTicks = true
            case "--offset-ms":
                timing.offsetMs = try parseDouble(for: arg)
            default:
                throw InjectorError.usageError("Unrecognised argument '\(arg)'")
            }
            index += 1
        }

        if timing.waitStdinTicks && timing.afterTicks != nil {
            throw InjectorError.usageError("Cannot combine --wait-stdin-ticks with --after-ticks")
        }

        if hudRect == nil, let hudX, let hudY, let hudW, let hudH {
            hudRect = CGRect(x: hudX, y: hudY, width: hudW, height: hudH)
        }

        let startPt: CGPoint?
        if let fromX, let fromY {
            startPt = CGPoint(x: fromX, y: fromY)
        } else if fromX != nil || fromY != nil {
            throw InjectorError.usageError("Both --from-x and --from-y must be provided together")
        } else {
            startPt = nil
        }

        let endPt: CGPoint?
        if let toX, let toY {
            endPt = CGPoint(x: toX, y: toY)
        } else if toX != nil || toY != nil {
            throw InjectorError.usageError("Both --to-x and --to-y must be provided together")
        } else {
            endPt = nil
        }

        guard let resolvedMode = modeToken?.lowercased() else {
            throw InjectorError.usageError("No mode specified (expected --preflight, drag, converging-hud-stop, esc-double, or --move-and-click)")
        }

        switch resolvedMode {
        case "preflight":
            return .preflight

        case "drag", "t4a":
            return .drag(
                startPt: startPt,
                endPt: endPt,
                deltaX: deltaX,
                deltaY: deltaY,
                steps: steps ?? 8,
                durationMs: durationMs,
                timing: timing,
                dryRun: dryRun
            )

        case "converging-hud-stop", "t4b", "hud-stop":
            let resolvedStop: CGPoint
            if let stopX, let stopY {
                resolvedStop = CGPoint(x: stopX, y: stopY)
            } else if let endPt {
                resolvedStop = endPt
            } else {
                throw InjectorError.usageError("converging-hud-stop requires --stop-x <pt> --stop-y <pt>")
            }
            return .convergingHUDStop(
                startPt: startPt,
                stopPt: resolvedStop,
                hudRect: hudRect,
                steps: steps ?? 12,
                travelMs: travelMs ?? 56.0,
                dwellMs: dwellMs,
                holdMs: holdMs ?? 24.0,
                timing: timing,
                dryRun: dryRun
            )

        case "esc-double", "t4c", "escx2":
            return .escDouble(
                spacingMs: spacingMs,
                holdMs: holdMs ?? 8.0,
                timing: timing,
                dryRun: dryRun
            )

        case "move-and-click", "t3b":
            guard let targetPt = endPt else {
                throw InjectorError.usageError("move-and-click requires --to <x>,<y> (or --to-x <pt> --to-y <pt>)")
            }
            return .moveAndClick(
                startPt: startPt,
                targetPt: targetPt,
                steps: steps ?? 12,
                travelMs: travelMs ?? 80.0,
                dwellMs: dwellMs,
                holdMs: holdMs ?? 24.0,
                timing: timing,
                dryRun: dryRun
            )

        default:
            throw InjectorError.usageError("Unknown mode '\(resolvedMode)'")
        }
    }

    private static func parsePointPair(_ raw: String, flag: String) throws -> (x: Double, y: Double) {
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2,
              let x = Double(parts[0]), x.isFinite,
              let y = Double(parts[1]), y.isFinite else {
            throw InjectorError.usageError("Expected '<x>,<y>' for \(flag)")
        }
        return (x, y)
    }

    private static func parseRectQuad(_ raw: String, flag: String) throws -> CGRect {
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 4,
              let x = Double(parts[0]), x.isFinite,
              let y = Double(parts[1]), y.isFinite,
              let w = Double(parts[2]), w.isFinite, w > 0,
              let h = Double(parts[3]), h.isFinite, h > 0 else {
            throw InjectorError.usageError("Expected '<x>,<y>,<width>,<height>' for \(flag)")
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - Output Helpers

    private static func writeJSONLine<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }

    private static func writeStdout(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    fileprivate enum BoundedStdinLineResult {
        case line(String)
        case eof
        case timedOut
    }

    private static func unblockInheritedTerminationSignals() {
        var mask = sigset_t()
        Darwin.sigemptyset(&mask)
        Darwin.sigaddset(&mask, SIGTERM)
        Darwin.sigaddset(&mask, SIGINT)
        Darwin.sigaddset(&mask, SIGHUP)
        Darwin.sigaddset(&mask, SIGQUIT)
        Darwin.sigaddset(&mask, SIGALRM)
        _ = Darwin.pthread_sigmask(SIG_UNBLOCK, &mask, nil)
        Darwin.signal(SIGTERM, SIG_DFL)
        Darwin.signal(SIGINT, SIG_DFL)
        Darwin.signal(SIGPIPE, SIG_IGN)
    }

    fileprivate static func writeAllFD(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                written += n
            }
        }
    }

    fileprivate static func readLineFromFDBounded(_ fd: Int32, timeoutMs: Int) -> BoundedStdinLineResult {
        let startNs = InjectorClock.ticksToNanoseconds(InjectorClock.nowTicks())
        let deadlineNs = startNs &+ UInt64(max(1, timeoutMs)) * 1_000_000
        var collected: [UInt8] = []
        collected.reserveCapacity(32)
        var chunk = [UInt8](repeating: 0, count: 64)

        while collected.count < 256 {
            let nowNs = InjectorClock.ticksToNanoseconds(InjectorClock.nowTicks())
            if nowNs >= deadlineNs {
                return .timedOut
            }
            let remainingMs = Int((deadlineNs - nowNs) / 1_000_000)
            let sliceMs = Int32(min(max(remainingMs, 1), 100))

            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollRC = Darwin.poll(&pfd, 1, sliceMs)
            if pollRC == 0 {
                continue
            }
            if pollRC < 0 {
                if Darwin.errno == EINTR {
                    continue
                }
                return collected.isEmpty ? .eof : .line(String(decoding: collected, as: UTF8.self))
            }

            let n = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if n < 0 {
                if Darwin.errno == EINTR {
                    continue
                }
                return collected.isEmpty ? .eof : .line(String(decoding: collected, as: UTF8.self))
            }
            if n == 0 {
                return collected.isEmpty ? .eof : .line(String(decoding: collected, as: UTF8.self))
            }
            for idx in 0..<n {
                let byte = chunk[idx]
                if byte == 0x0A {
                    return .line(String(decoding: collected, as: UTF8.self))
                }
                if byte != 0x0D && collected.count < 256 {
                    collected.append(byte)
                }
            }
        }
        return .line(String(decoding: collected, as: UTF8.self))
    }

    private static let usageText = """
    Usage:
      SkydiveHIDInjector --preflight
      SkydiveHIDInjector drag [--from-x <pt> --from-y <pt>] [--delta-x 40 --delta-y 0 | --to-x <pt> --to-y <pt>] [--steps 8] [--duration-ms 32] [--after-ticks <ticks> | --wait-stdin-ticks] [--offset-ms 40] [--delay-ms <ms>] [--dry-run]
      SkydiveHIDInjector converging-hud-stop --stop-x <pt> --stop-y <pt> [--from-x <pt> --from-y <pt>] [--hud-rect <x>,<y>,<w>,<h>] [--steps 12] [--travel-ms 56] [--after-ticks <ticks> | --wait-stdin-ticks] [--offset-ms 30] [--delay-ms <ms>] [--dry-run]
      SkydiveHIDInjector esc-double [--spacing-ms 400] [--hold-ms 8] [--after-ticks <ticks> | --wait-stdin-ticks] [--offset-ms 30] [--delay-ms <ms>] [--dry-run]
      SkydiveHIDInjector --move-and-click --to <x>,<y> [--from <x>,<y>] [--steps 12] [--travel-ms 80] [--dwell-ms 24] [--dry-run]

    All coordinates are global top-left Quartz points (+Y down).
    Every synthetic CGEvent is posted at .cghidEventTap with eventSourceUserData == 0.
    """
}
