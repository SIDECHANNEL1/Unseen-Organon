import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ObjectiveC

@_silgen_name("flock")
private func skydiveChartFlock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Monotonic Clock, SHA-256 & Global Top-Left Quartz Geometry

private enum ChartFixtureClock {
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
}

private enum ChartFixtureQuartzGeometry {
    /// Uses `CGDisplayBounds(CGMainDisplayID()).height` matching `QuartzScreenGeometry.mainDisplayHeightPt()`.
    static func mainDisplayHeightPt() -> CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    static func quartzRect(fromAppKit rect: CGRect) -> CGRect {
        let primaryHeight = mainDisplayHeightPt()
        return CGRect(
            x: rect.origin.x,
            y: primaryHeight - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }

    static func appKitRect(fromQuartz rect: CGRect) -> CGRect {
        let primaryHeight = mainDisplayHeightPt()
        return CGRect(
            x: rect.origin.x,
            y: primaryHeight - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }
}

private enum ChartFixtureDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Domain & Serializable JSON DTOs

private enum ChartKindOption: String, Codable, CaseIterable {
    case line
    case bar
    case pie

    var japaneseTitle: String {
        switch self {
        case .line:
            return "折れ線"
        case .bar:
            return "棒グラフ"
        case .pie:
            return "円グラフ"
        }
    }

    var accessibilityIdentifier: String {
        "chart-type-\(rawValue)"
    }
}

private enum LegendPlacementOption: String, Codable, CaseIterable {
    case top
    case bottom
    case right
    case none

    var japaneseTitle: String {
        switch self {
        case .top:
            return "上"
        case .bottom:
            return "下"
        case .right:
            return "右"
        case .none:
            return "なし"
        }
    }

    var accessibilityIdentifier: String {
        "legend-\(rawValue)"
    }
}

private struct ChartPointDTO: Codable, Equatable {
    var x: Double
    var y: Double

    init(_ pt: CGPoint) {
        self.x = Double(pt.x)
        self.y = Double(pt.y)
    }
}

private struct ChartRectDTO: Codable, Equatable {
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

private struct ChartSeriesPointDTO: Codable, Equatable {
    var label: String
    var value: Double
}

private struct ChartDocumentDTO: Codable, Equatable {
    var chartTitle: String
    var chartType: String
    var legendPlacement: String
    var series: [ChartSeriesPointDTO]

    static func makeSeeded(
        chartType: ChartKindOption = .line,
        legendPlacement: LegendPlacementOption = .top
    ) -> ChartDocumentDTO {
        ChartDocumentDTO(
            chartTitle: "2026 四半期売上推移",
            chartType: chartType.rawValue,
            legendPlacement: legendPlacement.rawValue,
            series: [
                ChartSeriesPointDTO(label: "Q1", value: 120),
                ChartSeriesPointDTO(label: "Q2", value: 165),
                ChartSeriesPointDTO(label: "Q3", value: 142),
                ChartSeriesPointDTO(label: "Q4", value: 210)
            ]
        )
    }
}

private struct ChartControlClickEventRecord: Codable, Equatable {
    var event: String = "chart_control_click"
    var pid: Int32
    var clickSequence: Int
    var controlID: String
    var category: String
    var selectedValue: String
    var mutatedDocument: Bool
    var chartTypeAfter: String
    var legendPlacementAfter: String
    var undoCountAfter: Int
    var mutationCountAfter: Int
    var documentSHA256After: String
    var clickedAtContinuousTicks: UInt64
    var clickedAtContinuousNs: UInt64
}

private struct ChartFixtureStateSnapshot: Codable, Equatable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: ChartRectDTO
    var chartTypeControlRectQuartzPt: ChartRectDTO
    var legendPlacementControlRectQuartzPt: ChartRectDTO
    var chartPreviewRectQuartzPt: ChartRectDTO
    var chartTypeOptionRectsQuartzPt: [String: ChartRectDTO]
    var legendPlacementOptionRectsQuartzPt: [String: ChartRectDTO]
    var chartType: String
    var legendPlacement: String
    var initialDocumentSHA256: String
    var documentSHA256: String
    var undoCount: Int
    var mutationCount: Int
    var totalClickCount: Int
    var recordedAtContinuousTicks: UInt64
}

// MARK: - CLI Configuration & Window Policy

private struct ChartFixtureConfiguration {
    var scratchDirURL: URL?
    var documentFileURL: URL
    var readyFileURL: URL?
    var stateFileURL: URL?
    var eventsLogURL: URL
    var initialChartType: ChartKindOption = .line
    var initialLegendPlacement: LegendPlacementOption = .top
    var initialQuartzOrigin: CGPoint?
    var autoQuitSeconds: Double?
    var keepFrontmost: Bool = false
    var seedOnly: Bool = false
    var dryRunConfig: Bool = false
}

private struct ChartFixtureDryRunConfigDTO: Codable, Equatable {
    var initialChartType: String
    var initialLegendPlacement: String
    var keepFrontmost: Bool
    var seedOnly: Bool
}

private enum ChartNonCooperativeActivator {
    static let nonCooperativeOptions: UInt = (1 << 0) | (1 << 1)

    @discardableResult
    static func invokeActivateWithOptions(on target: NSObject, options: UInt = nonCooperativeOptions) -> Bool {
        let selector = NSSelectorFromString("activateWithOptions:")
        guard target.responds(to: selector), let imp = target.method(for: selector) else {
            return false
        }
        typealias ActivateIMP = @convention(c) (UnsafeMutableRawPointer, Selector, UInt) -> Bool
        let fn = unsafeBitCast(imp, to: ActivateIMP.self)
        return fn(Unmanaged.passUnretained(target).toOpaque(), selector, options)
    }

    @discardableResult
    static func invokeActivateIgnoringOtherApps(on target: NSObject, ignoringOtherApps: Bool = true) -> Bool {
        let selector = NSSelectorFromString("activateIgnoringOtherApps:")
        guard target.responds(to: selector), let imp = target.method(for: selector) else {
            return false
        }
        typealias ActivateIMP = @convention(c) (UnsafeMutableRawPointer, Selector, Bool) -> Void
        let fn = unsafeBitCast(imp, to: ActivateIMP.self)
        fn(Unmanaged.passUnretained(target).toOpaque(), selector, ignoringOtherApps)
        return true
    }

    @MainActor
    static func activateCurrentProcess(app: NSApplication) {
        _ = invokeActivateWithOptions(on: NSRunningApplication.current, options: nonCooperativeOptions)
        if !invokeActivateIgnoringOtherApps(on: app, ignoringOtherApps: true) {
            app.activate()
        }
    }
}

@MainActor
private final class KeepFrontmostChartPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.becomesKeyOnlyIfNeeded = false
        self.hidesOnDeactivate = false
        // Strictly below SkydiveOverlayWindow (.statusBar == 25) and SkydiveHUDPanel (.statusBar + 1 == 26),
        // while staying above normal desktop windows (0) during opt-in live --eval-t1 runs.
        self.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 2)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.setAccessibilityRole(.window)
        self.setAccessibilitySubrole(.standardWindow)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Accessible Control Strip & Live Chart Preview Views

@MainActor
private final class AccessibleChartControlGroupView: NSView {
    private let groupTitle: String
    private let groupIdentifier: String
    var currentValueProvider: (() -> String)?

    init(title: String, identifier: String) {
        self.groupTitle = title
        self.groupIdentifier = identifier
        super.init(frame: .zero)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0).cgColor
        self.layer?.borderColor = NSColor(srgbRed: 0.141, green: 0.204, blue: 0.278, alpha: 1.0).cgColor
        self.layer?.borderWidth = 1.0
        self.layer?.cornerRadius = 7.0
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.group)
        self.setAccessibilityTitle(title)
        self.setAccessibilityLabel(title)
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override func accessibilityTitle() -> String? {
        groupTitle
    }

    override func accessibilityLabel() -> String? {
        groupTitle
    }

    override func accessibilityValue() -> Any? {
        currentValueProvider?()
    }
}

@MainActor
private final class ChartOptionButton: NSButton {
    let category: String
    let optionRawValue: String

    init(
        category: String,
        optionRawValue: String,
        japaneseTitle: String,
        groupJapaneseTitle: String,
        identifier: String,
        target: AnyObject?,
        action: Selector
    ) {
        self.category = category
        self.optionRawValue = optionRawValue
        super.init(frame: .zero)
        self.title = japaneseTitle
        self.target = target
        self.action = action
        self.bezelStyle = .regularSquare
        self.isBordered = true
        self.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.button)
        self.setAccessibilityTitle(japaneseTitle)
        self.setAccessibilityLabel("\(groupJapaneseTitle): \(japaneseTitle)")
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func updateSelectedAppearance(_ isSelected: Bool) {
        self.wantsLayer = true
        self.layer?.cornerRadius = 5.0
        self.layer?.borderWidth = isSelected ? 2.0 : 1.0
        if isSelected {
            self.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.27, blue: 0.36, alpha: 1.0).cgColor
            self.layer?.borderColor = NSColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0).cgColor
            self.contentTintColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
            self.setAccessibilityValue("選択中")
        } else {
            self.layer?.backgroundColor = NSColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0).cgColor
            self.layer?.borderColor = NSColor(srgbRed: 0.141, green: 0.204, blue: 0.278, alpha: 1.0).cgColor
            self.contentTintColor = NSColor(srgbRed: 0.604, green: 0.690, blue: 0.769, alpha: 1.0)
            self.setAccessibilityValue("未選択")
        }
    }
}

@MainActor
private final class ChartPreviewCanvasView: NSView {
    var chartType: ChartKindOption = .line {
        didSet { needsDisplay = true }
    }

    var legendPlacement: LegendPlacementOption = .top {
        didSet { needsDisplay = true }
    }

    var seriesValues: [Double] = [120, 165, 142, 210] {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.image)
        self.setAccessibilityTitle("グラフプレビュー")
        self.setAccessibilityIdentifier("chart-preview-canvas")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override func accessibilityValue() -> Any? {
        "種類=\(chartType.japaneseTitle), 凡例=\(legendPlacement.japaneseTitle)"
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else {
            return
        }
        let boundsRect = bounds
        ctx.setFillColor(CGColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0))
        ctx.fill(boundsRect)
        ctx.setStrokeColor(CGColor(srgbRed: 0.141, green: 0.204, blue: 0.278, alpha: 1.0))
        ctx.setLineWidth(1.5)
        ctx.stroke(boundsRect.insetBy(dx: 0.75, dy: 0.75))

        var plotRect = boundsRect.insetBy(dx: 22, dy: 20)
        var legendRect: CGRect?

        switch legendPlacement {
        case .top:
            legendRect = CGRect(x: plotRect.minX, y: plotRect.maxY - 26, width: 196, height: 22)
            plotRect.size.height = max(40, plotRect.height - 34)
        case .bottom:
            legendRect = CGRect(x: plotRect.minX, y: plotRect.minY, width: 196, height: 22)
            plotRect.origin.y += 34
            plotRect.size.height = max(40, plotRect.height - 34)
        case .right:
            legendRect = CGRect(x: plotRect.maxX - 96, y: plotRect.midY - 32, width: 92, height: 64)
            plotRect.size.width = max(80, plotRect.width - 108)
        case .none:
            legendRect = nil
        }

        if let legendRect {
            ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.18, blue: 0.26, alpha: 1.0))
            ctx.fill(legendRect)
            ctx.setStrokeColor(CGColor(srgbRed: 0.961, green: 0.725, blue: 0.259, alpha: 1.0))
            ctx.setLineWidth(1.5)
            ctx.stroke(legendRect)

            let swatch = CGRect(x: legendRect.minX + 8, y: legendRect.midY - 5, width: 14, height: 10)
            ctx.setFillColor(CGColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0))
            ctx.fill(swatch)
        }

        let maxValue = max(seriesValues.max() ?? 1.0, 1.0)
        let count = max(seriesValues.count, 1)

        switch chartType {
        case .line:
            ctx.setStrokeColor(CGColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0))
            ctx.setLineWidth(3.0)
            for (idx, val) in seriesValues.enumerated() {
                let x = plotRect.minX + (CGFloat(idx) + 0.5) * (plotRect.width / CGFloat(count))
                let y = plotRect.minY + CGFloat(val / maxValue) * (plotRect.height - 12)
                if idx == 0 {
                    ctx.move(to: CGPoint(x: x, y: y))
                } else {
                    ctx.addLine(to: CGPoint(x: x, y: y))
                }
            }
            ctx.strokePath()

        case .bar:
            let slotW = plotRect.width / CGFloat(count)
            let barW = max(18.0, slotW * 0.56)
            for (idx, val) in seriesValues.enumerated() {
                let barH = max(8.0, CGFloat(val / maxValue) * (plotRect.height - 8))
                let x = plotRect.minX + CGFloat(idx) * slotW + (slotW - barW) * 0.5
                let rect = CGRect(x: x, y: plotRect.minY, width: barW, height: barH)
                ctx.setFillColor(CGColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0))
                ctx.fill(rect)
            }

        case .pie:
            let radius = min(plotRect.width, plotRect.height) * 0.42
            let center = CGPoint(x: plotRect.midX, y: plotRect.midY)
            let total = max(seriesValues.reduce(0.0, +), 1.0)
            let palette: [CGColor] = [
                CGColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0),
                CGColor(srgbRed: 0.961, green: 0.725, blue: 0.259, alpha: 1.0),
                CGColor(srgbRed: 1.0, green: 0.361, blue: 0.541, alpha: 1.0),
                CGColor(srgbRed: 0.55, green: 0.82, blue: 0.46, alpha: 1.0)
            ]
            var startAngle: CGFloat = 0
            for (idx, val) in seriesValues.enumerated() {
                let sweep = CGFloat((val / total) * (.pi * 2.0))
                ctx.move(to: center)
                ctx.addArc(
                    center: center,
                    radius: radius,
                    startAngle: startAngle,
                    endAngle: startAngle + sweep,
                    clockwise: false
                )
                ctx.closePath()
                ctx.setFillColor(palette[idx % palette.count])
                ctx.fillPath()
                startAngle += sweep
            }
        }
    }
}

// MARK: - AppKit Controller

@MainActor
private final class ChartFixtureAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let config: ChartFixtureConfiguration
    private let encoder: JSONEncoder
    private let undoManager = UndoManager()

    private var window: NSWindow!
    private var chartTypeGroupView: AccessibleChartControlGroupView!
    private var legendGroupView: AccessibleChartControlGroupView!
    private var previewCanvasView: ChartPreviewCanvasView!
    private var chartTypeButtons: [ChartKindOption: ChartOptionButton] = [:]
    private var legendButtons: [LegendPlacementOption: ChartOptionButton] = [:]

    private var document: ChartDocumentDTO
    private var initialDocumentSHA256: String
    private var currentDocumentSHA256: String
    private var undoCount: Int = 0
    private var mutationCount: Int = 0
    private var totalClickCount: Int = 0
    private var flushSequence: Int = 0

    private var signalSources: [DispatchSourceSignal] = []
    private var keepFrontmostTimer: (any DispatchSourceTimer)?
    private var isShuttingDown: Bool = false

    init(
        config: ChartFixtureConfiguration,
        seededDocument: ChartDocumentDTO,
        seededSHA256: String
    ) {
        self.config = config
        self.document = seededDocument
        self.initialDocumentSHA256 = seededSHA256
        self.currentDocumentSHA256 = seededSHA256

        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = jsonEncoder
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        buildWindowHierarchy()
        precreateEventsLogFileIfNeeded(at: config.eventsLogURL)
        refreshControlVisualState()

        window.contentView?.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        if config.keepFrontmost {
            ChartNonCooperativeActivator.activateCurrentProcess(app: NSApp)
            installKeepFrontmostTimer()
        } else {
            NSApp.activate()
        }
        window.displayIfNeeded()

        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.publishReadinessWhenSurfaceCommitted(remainingChecks: 25)
            }
        }

        if let autoQuitSeconds = config.autoQuitSeconds, autoQuitSeconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + autoQuitSeconds) { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushFinalStateAndTerminate()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        keepFrontmostTimer?.cancel()
        keepFrontmostTimer = nil
        if let stateFileURL = config.stateFileURL, window != nil {
            writeSnapshotAtomically(captureStateSnapshot(status: "terminated"), to: stateFileURL)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        undoManager
    }

    private func publishReadinessWhenSurfaceCommitted(remainingChecks: Int) {
        guard window != nil else { return }
        window.orderFrontRegardless()
        if config.keepFrontmost && !isShuttingDown {
            let selfPID = Darwin.getpid()
            if !NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != selfPID {
                ChartNonCooperativeActivator.activateCurrentProcess(app: NSApp)
            }
        }
        if !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let winID = UInt32(max(0, window.windowNumber))
        if !Self.isWindowCommittedOnScreen(windowID: winID) && remainingChecks > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                MainActor.assumeIsolated {
                    self?.publishReadinessWhenSurfaceCommitted(remainingChecks: remainingChecks - 1)
                }
            }
            return
        }

        let snapshot = captureStateSnapshot(status: "ready")
        if let readyFileURL = config.readyFileURL {
            writeSnapshotAtomically(snapshot, to: readyFileURL)
        }
        if let stateFileURL = config.stateFileURL {
            writeSnapshotAtomically(snapshot, to: stateFileURL)
        }
        if var encoded = try? encoder.encode(snapshot) {
            encoded.append(0x0A)
            FileHandle.standardOutput.write(encoded)
        }
    }

    private static func isWindowCommittedOnScreen(windowID: UInt32) -> Bool {
        guard windowID > 0,
              let infoList = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else {
            return false
        }
        let numKey = kCGWindowNumber as String
        return infoList.contains { ($0[numKey] as? NSNumber)?.uint32Value == windowID }
    }

    private func installKeepFrontmostTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.config.keepFrontmost, !self.isShuttingDown, let win = self.window else {
                    return
                }
                let selfPID = Darwin.getpid()
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if !NSApp.isActive || frontPID != selfPID || !win.isKeyWindow {
                    win.orderFrontRegardless()
                }
                if !NSApp.isActive || frontPID != selfPID {
                    ChartNonCooperativeActivator.activateCurrentProcess(app: NSApp)
                }
            }
        }
        keepFrontmostTimer = timer
        timer.resume()
    }

    // MARK: - Control Actions, Undo & Atomic Document Persistence

    @objc
    private func handleChartOptionButton(_ sender: ChartOptionButton) {
        let ticks = ChartFixtureClock.nowTicks()
        let ns = ChartFixtureClock.ticksToNanoseconds(ticks)
        totalClickCount += 1

        var didMutate = false

        if sender.category == "chartType",
           let requested = ChartKindOption(rawValue: sender.optionRawValue) {
            if document.chartType != requested.rawValue {
                let previousType = document.chartType
                let previousLegend = document.legendPlacement
                applyDocumentMutation(
                    newChartType: requested.rawValue,
                    newLegendPlacement: previousLegend,
                    previousChartType: previousType,
                    previousLegendPlacement: previousLegend,
                    registerUndo: true
                )
                didMutate = true
            }
        } else if sender.category == "legendPlacement",
                  let requested = LegendPlacementOption(rawValue: sender.optionRawValue) {
            if document.legendPlacement != requested.rawValue {
                let previousType = document.chartType
                let previousLegend = document.legendPlacement
                applyDocumentMutation(
                    newChartType: previousType,
                    newLegendPlacement: requested.rawValue,
                    previousChartType: previousType,
                    previousLegendPlacement: previousLegend,
                    registerUndo: true
                )
                didMutate = true
            }
        }

        let eventRecord = ChartControlClickEventRecord(
            pid: Darwin.getpid(),
            clickSequence: totalClickCount,
            controlID: sender.accessibilityIdentifier(),
            category: sender.category,
            selectedValue: sender.optionRawValue,
            mutatedDocument: didMutate,
            chartTypeAfter: document.chartType,
            legendPlacementAfter: document.legendPlacement,
            undoCountAfter: undoCount,
            mutationCountAfter: mutationCount,
            documentSHA256After: currentDocumentSHA256,
            clickedAtContinuousTicks: ticks,
            clickedAtContinuousNs: ns
        )
        appendClickEventAtomically(eventRecord, to: config.eventsLogURL)
        persistLiveState(status: "running")
    }

    private func applyDocumentMutation(
        newChartType: String,
        newLegendPlacement: String,
        previousChartType: String,
        previousLegendPlacement: String,
        registerUndo: Bool
    ) {
        document.chartType = newChartType
        document.legendPlacement = newLegendPlacement
        mutationCount += 1

        if registerUndo {
            undoManager.beginUndoGrouping()
            undoManager.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    target.applyDocumentMutation(
                        newChartType: previousChartType,
                        newLegendPlacement: previousLegendPlacement,
                        previousChartType: newChartType,
                        previousLegendPlacement: newLegendPlacement,
                        registerUndo: false
                    )
                }
            }
            undoManager.endUndoGrouping()
            undoCount += 1
        }

        if let persisted = try? ChartDocumentStore.writeDocumentAtomically(
            document,
            to: config.documentFileURL,
            encoder: encoder
        ) {
            currentDocumentSHA256 = persisted.sha256
        }

        refreshControlVisualState()
        NSAccessibility.post(element: chartTypeGroupView as Any, notification: .valueChanged)
        NSAccessibility.post(element: legendGroupView as Any, notification: .valueChanged)
        NSAccessibility.post(element: previewCanvasView as Any, notification: .valueChanged)
    }

    private func refreshControlVisualState() {
        let activeType = ChartKindOption(rawValue: document.chartType) ?? .line
        let activeLegend = LegendPlacementOption(rawValue: document.legendPlacement) ?? .top

        for (option, button) in chartTypeButtons {
            button.updateSelectedAppearance(option == activeType)
        }
        for (option, button) in legendButtons {
            button.updateSelectedAppearance(option == activeLegend)
        }
        previewCanvasView.chartType = activeType
        previewCanvasView.legendPlacement = activeLegend
        previewCanvasView.seriesValues = document.series.map(\.value)
        window?.title = "SkydiveChartFixture — \(activeType.japaneseTitle) / 凡例:\(activeLegend.japaneseTitle)"
        window?.displayIfNeeded()
    }

    // MARK: - Window Construction

    private func buildWindowHierarchy() {
        let windowWidth: CGFloat = 600
        let windowHeight: CGFloat = 390
        let primaryBounds = CGDisplayBounds(CGMainDisplayID())

        let initialQuartzRect: CGRect
        if let customOrigin = config.initialQuartzOrigin {
            initialQuartzRect = CGRect(x: customOrigin.x, y: customOrigin.y, width: windowWidth, height: windowHeight)
        } else {
            let centeredX = max(40.0, (primaryBounds.width - windowWidth) * 0.5)
            let lowerHalfY = max(230.0, primaryBounds.height * 0.38)
            initialQuartzRect = CGRect(x: centeredX, y: lowerHalfY, width: windowWidth, height: windowHeight)
        }

        let appKitFrame = ChartFixtureQuartzGeometry.appKitRect(fromQuartz: initialQuartzRect)
        let createdWindow: NSWindow
        if config.keepFrontmost {
            createdWindow = KeepFrontmostChartPanel(contentRect: appKitFrame)
        } else {
            let plainWindow = NSWindow(
                contentRect: appKitFrame,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            plainWindow.hidesOnDeactivate = false
            plainWindow.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            plainWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            createdWindow = plainWindow
        }

        createdWindow.title = "SkydiveChartFixture"
        createdWindow.isReleasedWhenClosed = false
        createdWindow.backgroundColor = NSColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0)
        createdWindow.delegate = self
        self.window = createdWindow

        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0).cgColor
        createdWindow.contentView = rootView

        let outerStack = NSStackView()
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 14
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(outerStack)

        // 1. グラフの種類 control group
        let typeGroup = AccessibleChartControlGroupView(title: "グラフの種類", identifier: "chart-type-group")
        typeGroup.currentValueProvider = { [weak self] in
            let raw = self?.document.chartType ?? ChartKindOption.line.rawValue
            return (ChartKindOption(rawValue: raw) ?? .line).japaneseTitle
        }

        let typeRow = NSStackView()
        typeRow.orientation = .horizontal
        typeRow.alignment = .centerY
        typeRow.spacing = 10
        typeRow.translatesAutoresizingMaskIntoConstraints = false

        let typeLabel = NSTextField(labelWithString: "グラフの種類:")
        typeLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        typeLabel.textColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        typeLabel.setAccessibilityElement(false)
        typeRow.addArrangedSubview(typeLabel)

        for option in ChartKindOption.allCases {
            let button = ChartOptionButton(
                category: "chartType",
                optionRawValue: option.rawValue,
                japaneseTitle: option.japaneseTitle,
                groupJapaneseTitle: "グラフの種類",
                identifier: option.accessibilityIdentifier,
                target: self,
                action: #selector(handleChartOptionButton(_:))
            )
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 112),
                button.heightAnchor.constraint(equalToConstant: 34)
            ])
            chartTypeButtons[option] = button
            typeRow.addArrangedSubview(button)
        }

        typeGroup.addSubview(typeRow)
        NSLayoutConstraint.activate([
            typeGroup.heightAnchor.constraint(equalToConstant: 52),
            typeRow.leadingAnchor.constraint(equalTo: typeGroup.leadingAnchor, constant: 14),
            typeRow.trailingAnchor.constraint(lessThanOrEqualTo: typeGroup.trailingAnchor, constant: -14),
            typeRow.centerYAnchor.constraint(equalTo: typeGroup.centerYAnchor)
        ])
        outerStack.addArrangedSubview(typeGroup)
        typeGroup.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
        self.chartTypeGroupView = typeGroup

        // 2. 凡例の配置 control group
        let legendGroup = AccessibleChartControlGroupView(title: "凡例の配置", identifier: "legend-placement-group")
        legendGroup.currentValueProvider = { [weak self] in
            let raw = self?.document.legendPlacement ?? LegendPlacementOption.top.rawValue
            return (LegendPlacementOption(rawValue: raw) ?? .top).japaneseTitle
        }

        let legendRow = NSStackView()
        legendRow.orientation = .horizontal
        legendRow.alignment = .centerY
        legendRow.spacing = 10
        legendRow.translatesAutoresizingMaskIntoConstraints = false

        let legendLabel = NSTextField(labelWithString: "凡例の配置:")
        legendLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        legendLabel.textColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        legendLabel.setAccessibilityElement(false)
        legendRow.addArrangedSubview(legendLabel)

        for option in LegendPlacementOption.allCases {
            let button = ChartOptionButton(
                category: "legendPlacement",
                optionRawValue: option.rawValue,
                japaneseTitle: option.japaneseTitle,
                groupJapaneseTitle: "凡例の配置",
                identifier: option.accessibilityIdentifier,
                target: self,
                action: #selector(handleChartOptionButton(_:))
            )
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 84),
                button.heightAnchor.constraint(equalToConstant: 34)
            ])
            legendButtons[option] = button
            legendRow.addArrangedSubview(button)
        }

        legendGroup.addSubview(legendRow)
        NSLayoutConstraint.activate([
            legendGroup.heightAnchor.constraint(equalToConstant: 52),
            legendRow.leadingAnchor.constraint(equalTo: legendGroup.leadingAnchor, constant: 14),
            legendRow.trailingAnchor.constraint(lessThanOrEqualTo: legendGroup.trailingAnchor, constant: -14),
            legendRow.centerYAnchor.constraint(equalTo: legendGroup.centerYAnchor)
        ])
        outerStack.addArrangedSubview(legendGroup)
        legendGroup.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
        self.legendGroupView = legendGroup

        // 3. Live chart preview surface
        let preview = ChartPreviewCanvasView(frame: .zero)
        NSLayoutConstraint.activate([
            preview.heightAnchor.constraint(equalToConstant: 214)
        ])
        outerStack.addArrangedSubview(preview)
        preview.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
        self.previewCanvasView = preview

        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 18),
            outerStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 18),
            outerStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -18),
            outerStack.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -18)
        ])
    }

    // MARK: - Snapshot, Signals & File Persistence

    private func quartzRect(for view: NSView) -> CGRect {
        let inWindow = view.convert(view.bounds, to: nil)
        let inAppKitScreen = window.convertToScreen(inWindow)
        return ChartFixtureQuartzGeometry.quartzRect(fromAppKit: inAppKitScreen)
    }

    private func captureStateSnapshot(status: String) -> ChartFixtureStateSnapshot {
        let diskBytes = (try? Data(contentsOf: config.documentFileURL))
        let diskSHA = diskBytes.map(ChartFixtureDigest.sha256Hex) ?? currentDocumentSHA256
        currentDocumentSHA256 = diskSHA

        var typeRects: [String: ChartRectDTO] = [:]
        for (option, button) in chartTypeButtons {
            typeRects[option.rawValue] = ChartRectDTO(quartzRect(for: button))
        }

        var legendRects: [String: ChartRectDTO] = [:]
        for (option, button) in legendButtons {
            legendRects[option.rawValue] = ChartRectDTO(quartzRect(for: button))
        }

        return ChartFixtureStateSnapshot(
            status: status,
            pid: Darwin.getpid(),
            windowID: UInt32(max(0, window.windowNumber)),
            flushSequence: flushSequence,
            windowFrameQuartzPt: ChartRectDTO(ChartFixtureQuartzGeometry.quartzRect(fromAppKit: window.frame)),
            chartTypeControlRectQuartzPt: ChartRectDTO(quartzRect(for: chartTypeGroupView)),
            legendPlacementControlRectQuartzPt: ChartRectDTO(quartzRect(for: legendGroupView)),
            chartPreviewRectQuartzPt: ChartRectDTO(quartzRect(for: previewCanvasView)),
            chartTypeOptionRectsQuartzPt: typeRects,
            legendPlacementOptionRectsQuartzPt: legendRects,
            chartType: document.chartType,
            legendPlacement: document.legendPlacement,
            initialDocumentSHA256: initialDocumentSHA256,
            documentSHA256: diskSHA,
            undoCount: undoCount,
            mutationCount: mutationCount,
            totalClickCount: totalClickCount,
            recordedAtContinuousTicks: ChartFixtureClock.nowTicks()
        )
    }

    private func persistLiveState(status: String) {
        guard let stateFileURL = config.stateFileURL, window != nil else {
            return
        }
        writeSnapshotAtomically(captureStateSnapshot(status: status), to: stateFileURL)
    }

    private func handleSIGUSR1Flush() {
        flushSequence += 1
        persistLiveState(status: "flushed")
    }

    private func flushFinalStateAndTerminate() {
        isShuttingDown = true
        keepFrontmostTimer?.cancel()
        keepFrontmostTimer = nil
        flushSequence += 1
        persistLiveState(status: "terminating")
        NSApp.terminate(nil)
    }

    private func precreateEventsLogFileIfNeeded(at fileURL: URL) {
        let parentURL = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let flags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(fileURL.path, flags, mode_t(0o600))
        if fd >= 0 {
            _ = Darwin.close(fd)
        }
    }

    private func appendClickEventAtomically(_ record: ChartControlClickEventRecord, to fileURL: URL) {
        guard var lineData = try? encoder.encode(record) else { return }
        lineData.append(0x0A)
        let flags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(fileURL.path, flags, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }

        while skydiveChartFlock(fd, LOCK_EX) != 0 && Darwin.errno == EINTR {}
        defer { _ = skydiveChartFlock(fd, LOCK_UN) }

        lineData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var total = 0
            while total < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: total), rawBuffer.count - total)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                total += n
            }
        }
    }

    private func writeSnapshotAtomically(_ snapshot: ChartFixtureStateSnapshot, to fileURL: URL) {
        guard var data = try? encoder.encode(snapshot) else { return }
        data.append(0x0A)
        let parentURL = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    private func installSignalHandlers() {
        Darwin.signal(SIGUSR1, SIG_IGN)
        let usr1Source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1Source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleSIGUSR1Flush()
            }
        }
        usr1Source.resume()
        signalSources.append(usr1Source)

        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushFinalStateAndTerminate()
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }
}

// MARK: - Seeded Document Store

private enum ChartDocumentStore {
    static func loadOrSeedDocument(
        at fileURL: URL,
        defaultChartType: ChartKindOption,
        defaultLegendPlacement: LegendPlacementOption,
        encoder: JSONEncoder
    ) throws -> (document: ChartDocumentDTO, sha256: String) {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let existingBytes = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(ChartDocumentDTO.self, from: existingBytes)
            return (decoded, ChartFixtureDigest.sha256Hex(existingBytes))
        }
        let seeded = ChartDocumentDTO.makeSeeded(
            chartType: defaultChartType,
            legendPlacement: defaultLegendPlacement
        )
        let persisted = try writeDocumentAtomically(seeded, to: fileURL, encoder: encoder)
        return (seeded, persisted.sha256)
    }

    static func writeDocumentAtomically(
        _ document: ChartDocumentDTO,
        to fileURL: URL,
        encoder: JSONEncoder
    ) throws -> (bytes: Data, sha256: String) {
        let parentURL = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        var encoded = try encoder.encode(document)
        encoded.append(0x0A)
        try encoded.write(to: fileURL, options: .atomic)
        return (encoded, ChartFixtureDigest.sha256Hex(encoded))
    }
}

// MARK: - Entry Point

@main
enum ChartFixtureMain {
    @MainActor
    static func main() {
        unblockInheritedSignals()
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            FileHandle.standardOutput.write(Data((usageText + "\n").utf8))
            Darwin.exit(0)
        }

        let config: ChartFixtureConfiguration
        do {
            config = try parseConfiguration(args)
        } catch {
            FileHandle.standardError.write(Data("SkydiveChartFixture error: \(error)\n".utf8))
            Darwin.exit(64)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        if config.dryRunConfig {
            let dto = ChartFixtureDryRunConfigDTO(
                initialChartType: config.initialChartType.rawValue,
                initialLegendPlacement: config.initialLegendPlacement.rawValue,
                keepFrontmost: config.keepFrontmost,
                seedOnly: config.seedOnly
            )
            if var data = try? encoder.encode(dto) {
                data.append(0x0A)
                FileHandle.standardOutput.write(data)
                Darwin.exit(0)
            }
            Darwin.exit(1)
        }

        let seeded: (document: ChartDocumentDTO, sha256: String)
        do {
            seeded = try ChartDocumentStore.loadOrSeedDocument(
                at: config.documentFileURL,
                defaultChartType: config.initialChartType,
                defaultLegendPlacement: config.initialLegendPlacement,
                encoder: encoder
            )
        } catch {
            FileHandle.standardError.write(Data("SkydiveChartFixture document seed error: \(error)\n".utf8))
            Darwin.exit(70)
        }

        if config.seedOnly {
            let zeroRect = ChartRectDTO(.zero)
            let snapshot = ChartFixtureStateSnapshot(
                status: "seeded",
                pid: Darwin.getpid(),
                windowID: 0,
                flushSequence: 0,
                windowFrameQuartzPt: zeroRect,
                chartTypeControlRectQuartzPt: zeroRect,
                legendPlacementControlRectQuartzPt: zeroRect,
                chartPreviewRectQuartzPt: zeroRect,
                chartTypeOptionRectsQuartzPt: [:],
                legendPlacementOptionRectsQuartzPt: [:],
                chartType: seeded.document.chartType,
                legendPlacement: seeded.document.legendPlacement,
                initialDocumentSHA256: seeded.sha256,
                documentSHA256: seeded.sha256,
                undoCount: 0,
                mutationCount: 0,
                totalClickCount: 0,
                recordedAtContinuousTicks: ChartFixtureClock.nowTicks()
            )
            if let stateURL = config.stateFileURL, var data = try? encoder.encode(snapshot) {
                data.append(0x0A)
                try? data.write(to: stateURL, options: .atomic)
            }
            if var outData = try? encoder.encode(snapshot) {
                outData.append(0x0A)
                FileHandle.standardOutput.write(outData)
            }
            Darwin.exit(0)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ChartFixtureAppDelegate(
            config: config,
            seededDocument: seeded.document,
            seededSHA256: seeded.sha256
        )
        app.delegate = delegate
        app.run()
    }

    private static func unblockInheritedSignals() {
        var mask = sigset_t()
        Darwin.sigemptyset(&mask)
        Darwin.sigaddset(&mask, SIGTERM)
        Darwin.sigaddset(&mask, SIGINT)
        Darwin.sigaddset(&mask, SIGHUP)
        Darwin.sigaddset(&mask, SIGQUIT)
        Darwin.sigaddset(&mask, SIGALRM)
        Darwin.sigaddset(&mask, SIGUSR1)
        _ = Darwin.pthread_sigmask(SIG_UNBLOCK, &mask, nil)
        Darwin.signal(SIGTERM, SIG_DFL)
        Darwin.signal(SIGINT, SIG_DFL)
        Darwin.signal(SIGPIPE, SIG_IGN)
    }

    private enum ConfigParseError: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text):
                return text
            }
        }
    }

    private static func parseConfiguration(_ args: [String]) throws -> ChartFixtureConfiguration {
        var scratchDirURL: URL?
        var documentFileURL: URL?
        var readyFileURL: URL?
        var stateFileURL: URL?
        var eventsLogURL: URL?
        var chartType: ChartKindOption = .line
        var legendPlacement: LegendPlacementOption = .top
        var windowX: Double?
        var windowY: Double?
        var autoQuitSeconds: Double?
        var keepFrontmost = false
        var seedOnly = false
        var dryRunConfig = false

        var index = 0
        func nextValue(for flag: String) throws -> String {
            index += 1
            guard index < args.count else {
                throw ConfigParseError.message("Missing value after \(flag)")
            }
            return args[index]
        }

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--scratch-dir", "--scratch":
                scratchDirURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true).standardizedFileURL
            case "--document-file":
                documentFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--ready-file":
                readyFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--state-file":
                stateFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--events-log", "--events-jsonl":
                eventsLogURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--chart-type":
                let raw = try nextValue(for: arg)
                guard let parsed = ChartKindOption(rawValue: raw) else {
                    throw ConfigParseError.message("Invalid --chart-type '\(raw)' (expected line, bar, or pie)")
                }
                chartType = parsed
            case "--legend-placement":
                let raw = try nextValue(for: arg)
                guard let parsed = LegendPlacementOption(rawValue: raw) else {
                    throw ConfigParseError.message("Invalid --legend-placement '\(raw)' (expected top, bottom, right, or none)")
                }
                legendPlacement = parsed
            case "--window-x":
                let raw = try nextValue(for: arg)
                guard let val = Double(raw), val.isFinite else {
                    throw ConfigParseError.message("Invalid numeric --window-x '\(raw)'")
                }
                windowX = val
            case "--window-y":
                let raw = try nextValue(for: arg)
                guard let val = Double(raw), val.isFinite else {
                    throw ConfigParseError.message("Invalid numeric --window-y '\(raw)'")
                }
                windowY = val
            case "--auto-quit-seconds":
                let raw = try nextValue(for: arg)
                guard let val = Double(raw), val.isFinite, val > 0 else {
                    throw ConfigParseError.message("Invalid positive --auto-quit-seconds '\(raw)'")
                }
                autoQuitSeconds = val
            case "--keep-frontmost":
                keepFrontmost = true
            case "--seed-only":
                seedOnly = true
            case "--dry-run-config":
                dryRunConfig = true
            default:
                if arg.hasPrefix("-psn_") {
                    break
                }
                if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
                    if index + 1 < args.count && !args[index + 1].hasPrefix("-") {
                        index += 1
                    }
                    break
                }
                throw ConfigParseError.message("Unrecognised argument '\(arg)'")
            }
            index += 1
        }

        let baseDir = scratchDirURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-chart-fixture-\(Darwin.getpid())", isDirectory: true)
            .standardizedFileURL

        let resolvedDocURL = documentFileURL ?? baseDir.appendingPathComponent("chart-document.json", isDirectory: false)
        let resolvedReadyURL = readyFileURL ?? scratchDirURL?.appendingPathComponent("chart-ready.json", isDirectory: false)
        let resolvedStateURL = stateFileURL ?? baseDir.appendingPathComponent("chart-state.json", isDirectory: false)
        let resolvedEventsURL = eventsLogURL ?? baseDir.appendingPathComponent("chart-events.jsonl", isDirectory: false)

        let originPt: CGPoint?
        if let windowX, let windowY {
            originPt = CGPoint(x: windowX, y: windowY)
        } else if windowX != nil || windowY != nil {
            throw ConfigParseError.message("Both --window-x and --window-y must be provided together")
        } else {
            originPt = nil
        }

        return ChartFixtureConfiguration(
            scratchDirURL: scratchDirURL,
            documentFileURL: resolvedDocURL,
            readyFileURL: resolvedReadyURL,
            stateFileURL: resolvedStateURL,
            eventsLogURL: resolvedEventsURL,
            initialChartType: chartType,
            initialLegendPlacement: legendPlacement,
            initialQuartzOrigin: originPt,
            autoQuitSeconds: autoQuitSeconds,
            keepFrontmost: keepFrontmost,
            seedOnly: seedOnly,
            dryRunConfig: dryRunConfig
        )
    }

    private static let usageText = """
    Usage:
      SkydiveChartFixture [--scratch-dir <dir>] [--document-file <path>] [--ready-file <path>] [--state-file <path>] [--events-log <path>] [--chart-type line|bar|pie] [--legend-placement top|bottom|right|none] [--window-x <pt> --window-y <pt>] [--keep-frontmost] [--seed-only] [--auto-quit-seconds <sec>]
    """
}
