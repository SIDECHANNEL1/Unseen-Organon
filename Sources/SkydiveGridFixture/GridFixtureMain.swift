import AppKit
import CoreGraphics
import Darwin
import Foundation
import ObjectiveC

@_silgen_name("flock")
private func skydiveGridFlock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Monotonic Continuous Clock & Quartz Geometry

private enum FixtureClock {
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

private enum FixtureQuartzGeometry {
    /// Matches `SkydiveCore.QuartzScreenGeometry.mainDisplayHeightPt()` (`CGDisplayBounds(CGMainDisplayID()).height`).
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

// MARK: - Serializable JSONL / State DTOs

private struct FixturePointDTO: Codable, Equatable {
    var x: Double
    var y: Double

    init(_ point: CGPoint) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }
}

private struct FixtureRectDTO: Codable, Equatable {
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

private struct GridButtonDescriptorDTO: Codable, Equatable {
    var stepIndex: Int
    var title: String
    var accessibilityIdentifier: String
    var refusesFirstResponder: Bool
    var frameQuartzPt: FixtureRectDTO
    var centerQuartzPt: FixturePointDTO
}

/// Exact JSONL click record appended to `<scratch>/grid-events.jsonl` on every `Step 1..6` press.
private struct GridClickEventRecord: Codable, Equatable {
    var event: String = "button_click"
    var pid: Int32
    var stepIndex: Int
    var buttonTitle: String
    var clickSequence: Int
    var clickedAtContinuousTicks: UInt64
    var clickedAtContinuousNs: UInt64
    var draftText: String
    var draftIntact: Bool
    var textViewFocused: Bool
}

/// Readiness & live state snapshot written to `<scratch>/grid-ready.json`, `<scratch>/grid-state.json`, and `stdout`.
private struct GridFixtureStateSnapshot: Codable, Equatable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var windowFrameQuartzPt: FixtureRectDTO
    var dragAreaQuartzPt: FixtureRectDTO
    var draftTextViewQuartzPt: FixtureRectDTO
    var buttons: [GridButtonDescriptorDTO]
    var draftText: String
    var expectedDraftText: String
    var draftIntact: Bool
    var textViewFocused: Bool
    var caretLocationUTF16: Int
    var clickCount: Int
    var clickedSteps: [Int]
    var recordedAtContinuousTicks: UInt64
}

// MARK: - CLI Configuration

private struct GridFixtureConfiguration {
    static let defaultUncommittedDraft = "編集中ドラフト"

    var scratchDirURL: URL?
    var eventsLogURL: URL
    var readyFileURL: URL?
    var stateFileURL: URL?
    var initialDraftText: String
    var initialQuartzOrigin: CGPoint?
    var autoQuitSeconds: Double?
    var keepFrontmost: Bool = false
    var dryRunConfig: Bool = false
}

private struct GridFixtureWindowPolicy {
    var windowLevel: NSWindow.Level
    var hidesOnDeactivate: Bool
    var collectionBehavior: NSWindow.CollectionBehavior
    var usesNonCooperativeActivation: Bool
    var usesNonDeactivatingFloatingPanel: Bool

    static func resolve(keepFrontmost: Bool) -> GridFixtureWindowPolicy {
        if keepFrontmost {
            // Opt-in `--eval-live-click` gate only: use a non-deactivating floating NSPanel at `.screenSaver` (1000)
            // so that when macOS 27 restores focus to the prior app (~1.4 s into an external HTTPS model call):
            // 1) AppKit / Stage Manager / Full-Screen Spaces never demote or shelve the surface (`kCGWindowIsOnscreen == true`),
            // 2) the window sits strictly above normal (0), floating (3), modal (8), Dock/StageManager (20),
            //    menu bar (24), status bar / Conduit overlays (25), and pop-up menus (101),
            // 3) yet remains strictly below `CGWindowLevelForKey(.cursorWindow)` (and `.assistiveTechHighWindow` 1500)
            //    with `AXStandardWindow` subrole so genuine higher-level occlusion or closed/offscreen state still fails closed.
            return GridFixtureWindowPolicy(
                windowLevel: .screenSaver,
                hidesOnDeactivate: false,
                collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle],
                usesNonCooperativeActivation: true,
                usesNonDeactivatingFloatingPanel: true
            )
        }
        // Default & T4 mode (unchanged): plain NSWindow at .floating - 1 (2) strictly below SkydiveHUDPanel (.floating == 3).
        return GridFixtureWindowPolicy(
            windowLevel: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1),
            hidesOnDeactivate: false,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary],
            usesNonCooperativeActivation: false,
            usesNonDeactivatingFloatingPanel: false
        )
    }
}

private enum FixtureNonCooperativeActivator {
    /// `NSApplicationActivateAllWindows (1 << 0) | NSApplicationActivateIgnoringOtherApps (1 << 1)`.
    static let nonCooperativeOptions: UInt = (1 << 0) | (1 << 1)

    @discardableResult
    static func invokeActivateWithOptions(on target: NSObject, options: UInt = nonCooperativeOptions) -> Bool {
        let selector = NSSelectorFromString("activateWithOptions:")
        guard target.responds(to: selector) else {
            return false
        }
        let impOpt: IMP? = target.method(for: selector)
        guard let imp = impOpt else {
            return false
        }
        typealias ActivateWithOptionsIMP = @convention(c) (UnsafeMutableRawPointer, Selector, UInt) -> Bool
        let fn = unsafeBitCast(imp, to: ActivateWithOptionsIMP.self)
        return fn(Unmanaged.passUnretained(target).toOpaque(), selector, options)
    }

    @discardableResult
    static func invokeActivateIgnoringOtherApps(on target: NSObject, ignoringOtherApps: Bool = true) -> Bool {
        let selector = NSSelectorFromString("activateIgnoringOtherApps:")
        guard target.responds(to: selector) else {
            return false
        }
        let impOpt: IMP? = target.method(for: selector)
        guard let imp = impOpt else {
            return false
        }
        typealias ActivateIgnoringOtherAppsIMP = @convention(c) (UnsafeMutableRawPointer, Selector, Bool) -> Void
        let fn = unsafeBitCast(imp, to: ActivateIgnoringOtherAppsIMP.self)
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

private struct GridFixtureDryRunConfigDTO: Codable, Equatable {
    var keepFrontmost: Bool
    var windowLevelRawValue: Int
    var floatingLevelRawValue: Int
    var dockLevelRawValue: Int
    var statusBarLevelRawValue: Int
    var popUpMenuLevelRawValue: Int
    var cursorCeilingLevelRawValue: Int
    var floatsAboveNormalAndFloatingWindows: Bool
    var floatsAboveDockAndStatusWindows: Bool
    var hidesOnDeactivate: Bool
    var canJoinAllSpaces: Bool
    var fullScreenAuxiliary: Bool
    var stationary: Bool
    var ignoresCycle: Bool
    var usesNonCooperativeActivation: Bool
    var usesNonDeactivatingFloatingPanel: Bool
}

@MainActor
private final class KeepFrontmostGridPanel: NSPanel {
    init(
        contentRect: NSRect,
        policy: GridFixtureWindowPolicy
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.becomesKeyOnlyIfNeeded = false
        self.hidesOnDeactivate = policy.hidesOnDeactivate
        self.level = policy.windowLevel
        self.collectionBehavior = policy.collectionBehavior
        self.setAccessibilityRole(.window)
        self.setAccessibilitySubrole(.standardWindow)
    }

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        true
    }
}

// MARK: - Focus-Preserving Controls

@MainActor
private final class NonFocusingStepButton: NSButton {
    let stepIndex: Int

    init(stepIndex: Int, target: AnyObject?, action: Selector) {
        self.stepIndex = stepIndex
        super.init(frame: .zero)
        let label = "Step \(stepIndex)"
        self.title = label
        self.target = target
        self.action = action
        self.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        self.refusesFirstResponder = true
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setAccessibilityRole(.button)
        self.setAccessibilityTitle(label)
        self.setAccessibilityLabel(label)
        self.setAccessibilityIdentifier("step-button-\(stepIndex)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
private final class NonFocusingDragPadView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.12, blue: 0.17, alpha: 1.0).cgColor
        self.layer?.borderColor = NSColor(srgbRed: 0.14, green: 0.20, blue: 0.28, alpha: 1.0).cgColor
        self.layer?.borderWidth = 1.0
        self.layer?.cornerRadius = 6.0
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setAccessibilityRole(.group)
        self.setAccessibilityLabel("T4a Drag Surface")
        self.setAccessibilityIdentifier("grid-drag-surface")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

// MARK: - AppKit Fixture Controller

@MainActor
private final class GridFixtureAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextViewDelegate {
    private let config: GridFixtureConfiguration
    private let encoder: JSONEncoder

    private var window: NSWindow!
    private var stepButtons: [NonFocusingStepButton] = []
    private var dragPadView: NonFocusingDragPadView!
    private var draftScrollView: NSScrollView!
    private var draftTextView: NSTextView!

    private var clickSequence: Int = 0
    private var clickedSteps: [Int] = []
    private var signalSources: [DispatchSourceSignal] = []
    private var keepFrontmostTimer: (any DispatchSourceTimer)?
    private var workspaceFocusObservers: [NSObjectProtocol] = []
    private var isShuttingDown: Bool = false

    init(config: GridFixtureConfiguration) {
        self.config = config
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = jsonEncoder
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installTerminationSignalHandlers()
        buildWindowHierarchy()
        precreateEventsLogFileIfNeeded(at: config.eventsLogURL)

        window.contentView?.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        if config.keepFrontmost {
            FixtureNonCooperativeActivator.activateCurrentProcess(app: NSApp)
        } else {
            NSApp.activate()
        }
        _ = window.makeFirstResponder(draftTextView)

        // Position blinking insertion caret at the end of uncommitted "編集中ドラフト" without selecting/replacing it.
        let endLocation = (draftTextView.string as NSString).length
        draftTextView.setSelectedRange(NSRange(location: endLocation, length: 0))
        window.displayIfNeeded()

        // Publish readiness only after NSApplication enters its live post-launch event loop and WindowServer lists the surface.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.publishReadinessWhenSurfaceCommitted(remainingChecks: 25)
            }
        }

        if config.keepFrontmost {
            installKeepFrontmostTimer()
        }

        if let autoQuitSeconds = config.autoQuitSeconds, autoQuitSeconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + autoQuitSeconds) { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushFinalStateAndTerminate()
                }
            }
        }
    }

    private func publishReadinessWhenSurfaceCommitted(remainingChecks: Int) {
        guard window != nil else {
            return
        }
        window.orderFrontRegardless()
        if config.keepFrontmost && !isShuttingDown {
            let selfPID = Darwin.getpid()
            if !NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != selfPID {
                FixtureNonCooperativeActivator.activateCurrentProcess(app: NSApp)
            }
        }
        if !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        if window.firstResponder !== draftTextView {
            _ = window.makeFirstResponder(draftTextView)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let winID = UInt32(max(0, window.windowNumber))
        let committedInWindowServer = Self.isWindowCommittedOnScreen(windowID: winID)
        if !committedInWindowServer && remainingChecks > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                MainActor.assumeIsolated {
                    self?.publishReadinessWhenSurfaceCommitted(remainingChecks: remainingChecks - 1)
                }
            }
            return
        }

        let readySnapshot = captureStateSnapshot(status: "ready")
        if let readyFileURL = config.readyFileURL {
            writeSnapshotAtomically(readySnapshot, to: readyFileURL)
        }
        if let stateFileURL = config.stateFileURL {
            writeSnapshotAtomically(readySnapshot, to: stateFileURL)
        }
        emitStdoutSnapshot(readySnapshot)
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
        for entry in infoList {
            if let num = entry[numKey] as? NSNumber, num.uint32Value == windowID {
                return true
            }
        }
        return false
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

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        teardownKeepFrontmostMonitors()
        if let stateFileURL = config.stateFileURL, window != nil {
            let finalSnapshot = captureStateSnapshot(status: "terminated")
            writeSnapshotAtomically(finalSnapshot, to: stateFileURL)
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        reassertFrontmostIfConfigured()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func textDidChange(_ notification: Notification) {
        persistLiveState()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        persistLiveState()
    }

    func windowDidResignKey(_ notification: Notification) {
        persistLiveState()
        reassertFrontmostIfConfigured()
    }

    private func installKeepFrontmostTimer() {
        let center = NSWorkspace.shared.notificationCenter
        let selfPID = Darwin.getpid()

        let activateToken = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier == selfPID {
                return
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reassertFrontmostIfConfigured()
            }
        }
        let deactivateToken = center.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != selfPID {
                return
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reassertFrontmostIfConfigured()
            }
        }
        workspaceFocusObservers = [activateToken, deactivateToken]

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(20),
            repeating: .milliseconds(20),
            leeway: .milliseconds(3)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reassertFrontmostIfConfigured()
            }
        }
        keepFrontmostTimer = timer
        timer.resume()
    }

    private func teardownKeepFrontmostMonitors() {
        keepFrontmostTimer?.cancel()
        keepFrontmostTimer = nil
        if !workspaceFocusObservers.isEmpty {
            let center = NSWorkspace.shared.notificationCenter
            for token in workspaceFocusObservers {
                center.removeObserver(token)
            }
            workspaceFocusObservers.removeAll()
        }
    }

    private func reassertFrontmostIfConfigured() {
        guard config.keepFrontmost, !isShuttingDown, let window else {
            return
        }
        let policy = GridFixtureWindowPolicy.resolve(keepFrontmost: true)
        if window.level != policy.windowLevel {
            window.level = policy.windowLevel
        }
        let selfPID = Darwin.getpid()
        let workspaceFrontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let isFrontmostAndKey = NSApp.isActive && window.isKeyWindow && (workspaceFrontPID == selfPID)
        window.orderFrontRegardless()
        if !isFrontmostAndKey {
            FixtureNonCooperativeActivator.activateCurrentProcess(app: NSApp)
            window.makeKeyAndOrderFront(nil)
        }
        if window.firstResponder !== draftTextView {
            _ = window.makeFirstResponder(draftTextView)
        }
    }

    @objc
    private func handleStepButtonClick(_ sender: NonFocusingStepButton) {
        let clickedTicks = FixtureClock.nowTicks()
        let clickedNs = FixtureClock.ticksToNanoseconds(clickedTicks)

        clickSequence += 1
        clickedSteps.append(sender.stepIndex)

        let currentDraft = draftTextView.string
        let isFocused = (window.firstResponder === draftTextView)
        let record = GridClickEventRecord(
            pid: Darwin.getpid(),
            stepIndex: sender.stepIndex,
            buttonTitle: sender.title,
            clickSequence: clickSequence,
            clickedAtContinuousTicks: clickedTicks,
            clickedAtContinuousNs: clickedNs,
            draftText: currentDraft,
            draftIntact: currentDraft == config.initialDraftText,
            textViewFocused: isFocused
        )

        appendClickEventAtomically(record, to: config.eventsLogURL)
        persistLiveState()
    }

    private func persistLiveState() {
        guard let stateFileURL = config.stateFileURL, window != nil else {
            return
        }
        let snapshot = captureStateSnapshot(status: "running")
        writeSnapshotAtomically(snapshot, to: stateFileURL)
    }

    private func flushFinalStateAndTerminate() {
        isShuttingDown = true
        teardownKeepFrontmostMonitors()
        if let stateFileURL = config.stateFileURL, window != nil {
            let snapshot = captureStateSnapshot(status: "terminating")
            writeSnapshotAtomically(snapshot, to: stateFileURL)
        }
        NSApp.terminate(nil)
    }

    // MARK: - Window & View Construction

    private func buildWindowHierarchy() {
        let windowWidth: CGFloat = 560
        let windowHeight: CGFloat = 340
        let primaryBounds = CGDisplayBounds(CGMainDisplayID())

        let initialQuartzRect: CGRect
        if let customOrigin = config.initialQuartzOrigin {
            initialQuartzRect = CGRect(
                x: customOrigin.x,
                y: customOrigin.y,
                width: windowWidth,
                height: windowHeight
            )
        } else {
            // Place in lower-centre of primary screen so top-anchored SkydiveHUDPanel never overlaps Step 1..6.
            let centeredX = max(40.0, (primaryBounds.width - windowWidth) * 0.5)
            let lowerHalfY = max(240.0, primaryBounds.height * 0.42)
            initialQuartzRect = CGRect(
                x: centeredX,
                y: lowerHalfY,
                width: windowWidth,
                height: windowHeight
            )
        }

        let appKitFrame = FixtureQuartzGeometry.appKitRect(fromQuartz: initialQuartzRect)
        let windowPolicy = GridFixtureWindowPolicy.resolve(keepFrontmost: config.keepFrontmost)
        let createdWindow: NSWindow
        if windowPolicy.usesNonDeactivatingFloatingPanel {
            createdWindow = KeepFrontmostGridPanel(
                contentRect: appKitFrame,
                policy: windowPolicy
            )
        } else {
            let plainWindow = NSWindow(
                contentRect: appKitFrame,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            plainWindow.hidesOnDeactivate = windowPolicy.hidesOnDeactivate
            plainWindow.level = windowPolicy.windowLevel
            plainWindow.collectionBehavior = windowPolicy.collectionBehavior
            createdWindow = plainWindow
        }
        createdWindow.title = "SkydiveGridFixture"
        createdWindow.isReleasedWhenClosed = false
        createdWindow.backgroundColor = NSColor(srgbRed: 0.05, green: 0.07, blue: 0.10, alpha: 1.0)
        createdWindow.delegate = self
        self.window = createdWindow

        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor(srgbRed: 0.05, green: 0.07, blue: 0.10, alpha: 1.0).cgColor
        createdWindow.contentView = rootView

        let outerStack = NSStackView()
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 14
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(outerStack)

        // 2x3 grid of refusesFirstResponder buttons: Step 1..6
        var createdButtons: [NonFocusingStepButton] = []
        createdButtons.reserveCapacity(6)

        for row in 0..<2 {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.spacing = 12
            rowStack.translatesAutoresizingMaskIntoConstraints = false

            for col in 0..<3 {
                let stepIndex = row * 3 + col + 1
                let button = NonFocusingStepButton(
                    stepIndex: stepIndex,
                    target: self,
                    action: #selector(handleStepButtonClick(_:))
                )
                NSLayoutConstraint.activate([
                    button.heightAnchor.constraint(equalToConstant: 48),
                    button.widthAnchor.constraint(greaterThanOrEqualToConstant: 156)
                ])
                createdButtons.append(button)
                rowStack.addArrangedSubview(button)
            }

            outerStack.addArrangedSubview(rowStack)
            rowStack.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
        }
        self.stepButtons = createdButtons

        // Dedicated non-focusing drag pad for T4a 40 pt drag inside SkydiveGridFixture
        let pad = NonFocusingDragPadView(frame: .zero)
        let padLabel = NSTextField(labelWithString: "T4a Physical Drag Surface (40 pt)")
        padLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        padLabel.textColor = NSColor(srgbRed: 0.60, green: 0.69, blue: 0.77, alpha: 1.0)
        padLabel.translatesAutoresizingMaskIntoConstraints = false
        pad.addSubview(padLabel)
        NSLayoutConstraint.activate([
            pad.heightAnchor.constraint(equalToConstant: 42),
            padLabel.centerXAnchor.constraint(equalTo: pad.centerXAnchor),
            padLabel.centerYAnchor.constraint(equalTo: pad.centerYAnchor)
        ])
        outerStack.addArrangedSubview(pad)
        pad.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
        self.dragPadView = pad

        // Focused editable NSTextView containing uncommitted "編集中ドラフト" with blinking caret
        let scrollView = NSScrollView(frame: .zero)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .lineBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(srgbRed: 0.08, green: 0.12, blue: 0.17, alpha: 1.0)

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(containerSize: NSSize(width: windowWidth - 40, height: 10_000))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)

        let textView = NSTextView(
            frame: NSRect(x: 0, y: 0, width: windowWidth - 40, height: 84),
            textContainer: textContainer
        )
        textView.minSize = NSSize(width: 0, height: 84)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = NSColor(srgbRed: 0.08, green: 0.12, blue: 0.17, alpha: 1.0)
        textView.textColor = NSColor(srgbRed: 0.92, green: 0.97, blue: 1.0, alpha: 1.0)
        textView.insertionPointColor = NSColor(srgbRed: 0.22, green: 0.85, blue: 0.96, alpha: 1.0)
        textView.font = NSFont.systemFont(ofSize: 16, weight: .regular)
        textView.string = config.initialDraftText
        textView.delegate = self
        textView.setAccessibilityLabel("Uncommitted Draft Editor")
        textView.setAccessibilityIdentifier("draft-text-view")

        scrollView.documentView = textView
        NSLayoutConstraint.activate([
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 88)
        ])
        outerStack.addArrangedSubview(scrollView)
        scrollView.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        self.draftScrollView = scrollView
        self.draftTextView = textView

        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 18),
            outerStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 18),
            outerStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -18),
            outerStack.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -18)
        ])
    }

    // MARK: - Geometry Snapshot & Atomic Persistence

    private func quartzRect(for view: NSView) -> CGRect {
        let inWindow = view.convert(view.bounds, to: nil)
        let inAppKitScreen = window.convertToScreen(inWindow)
        return FixtureQuartzGeometry.quartzRect(fromAppKit: inAppKitScreen)
    }

    private func captureStateSnapshot(status: String) -> GridFixtureStateSnapshot {
        let windowQuartz = FixtureQuartzGeometry.quartzRect(fromAppKit: window.frame)
        let dragQuartz = quartzRect(for: dragPadView)
        let draftQuartz = quartzRect(for: draftScrollView)

        let buttonDTOs: [GridButtonDescriptorDTO] = stepButtons.map { button in
            let rect = quartzRect(for: button)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            return GridButtonDescriptorDTO(
                stepIndex: button.stepIndex,
                title: button.title,
                accessibilityIdentifier: "step-button-\(button.stepIndex)",
                refusesFirstResponder: button.refusesFirstResponder,
                frameQuartzPt: FixtureRectDTO(rect),
                centerQuartzPt: FixturePointDTO(center)
            )
        }

        let currentDraft = draftTextView.string
        let selectedLocation = draftTextView.selectedRange().location
        let winID = UInt32(max(0, window.windowNumber))

        return GridFixtureStateSnapshot(
            status: status,
            pid: Darwin.getpid(),
            windowID: winID,
            windowFrameQuartzPt: FixtureRectDTO(windowQuartz),
            dragAreaQuartzPt: FixtureRectDTO(dragQuartz),
            draftTextViewQuartzPt: FixtureRectDTO(draftQuartz),
            buttons: buttonDTOs,
            draftText: currentDraft,
            expectedDraftText: config.initialDraftText,
            draftIntact: currentDraft == config.initialDraftText,
            textViewFocused: window.firstResponder === draftTextView,
            caretLocationUTF16: selectedLocation,
            clickCount: clickSequence,
            clickedSteps: clickedSteps,
            recordedAtContinuousTicks: FixtureClock.nowTicks()
        )
    }

    private func appendClickEventAtomically(_ record: GridClickEventRecord, to fileURL: URL) {
        guard var lineData = try? encoder.encode(record) else {
            return
        }
        lineData.append(0x0A)

        let parentURL = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )

        let flags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(fileURL.path, flags, mode_t(0o600))
        guard fd >= 0 else {
            return
        }
        defer {
            _ = Darwin.close(fd)
        }

        while skydiveGridFlock(fd, LOCK_EX) != 0 && Darwin.errno == EINTR {}
        defer {
            _ = skydiveGridFlock(fd, LOCK_UN)
        }

        lineData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var writtenTotal = 0
            while writtenTotal < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: writtenTotal), rawBuffer.count - writtenTotal)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                writtenTotal += n
            }
        }
    }

    private func writeSnapshotAtomically(_ snapshot: GridFixtureStateSnapshot, to fileURL: URL) {
        guard var data = try? encoder.encode(snapshot) else {
            return
        }
        data.append(0x0A)
        let parentURL = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    private func emitStdoutSnapshot(_ snapshot: GridFixtureStateSnapshot) {
        guard var data = try? encoder.encode(snapshot) else {
            return
        }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }

    private func installTerminationSignalHandlers() {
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

// MARK: - Main Entry Point

@main
enum GridFixtureMain {
    @MainActor
    static func main() {
        unblockInheritedTerminationSignals()
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            FileHandle.standardOutput.write(Data((usageText + "\n").utf8))
            Darwin.exit(0)
        }

        let config: GridFixtureConfiguration
        do {
            config = try parseConfiguration(args)
        } catch {
            FileHandle.standardError.write(Data("SkydiveGridFixture error: \(error)\n".utf8))
            Darwin.exit(64)
        }

        if config.dryRunConfig {
            let policy = GridFixtureWindowPolicy.resolve(keepFrontmost: config.keepFrontmost)
            let floatingRaw = NSWindow.Level.floating.rawValue
            let dockRaw = Int(CGWindowLevelForKey(.dockWindow))
            let statusBarRaw = NSWindow.Level.statusBar.rawValue
            let popUpMenuRaw = NSWindow.Level.popUpMenu.rawValue
            let cursorCeilingRaw = Int(CGWindowLevelForKey(.cursorWindow))
            let levelRaw = policy.windowLevel.rawValue
            let dto = GridFixtureDryRunConfigDTO(
                keepFrontmost: config.keepFrontmost,
                windowLevelRawValue: levelRaw,
                floatingLevelRawValue: floatingRaw,
                dockLevelRawValue: dockRaw,
                statusBarLevelRawValue: statusBarRaw,
                popUpMenuLevelRawValue: popUpMenuRaw,
                cursorCeilingLevelRawValue: cursorCeilingRaw,
                floatsAboveNormalAndFloatingWindows: levelRaw > floatingRaw,
                floatsAboveDockAndStatusWindows: levelRaw > dockRaw && levelRaw > statusBarRaw && levelRaw > popUpMenuRaw,
                hidesOnDeactivate: policy.hidesOnDeactivate,
                canJoinAllSpaces: policy.collectionBehavior.contains(.canJoinAllSpaces),
                fullScreenAuxiliary: policy.collectionBehavior.contains(.fullScreenAuxiliary),
                stationary: policy.collectionBehavior.contains(.stationary),
                ignoresCycle: policy.collectionBehavior.contains(.ignoresCycle),
                usesNonCooperativeActivation: policy.usesNonCooperativeActivation,
                usesNonDeactivatingFloatingPanel: policy.usesNonDeactivatingFloatingPanel
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if var encoded = try? encoder.encode(dto) {
                encoded.append(0x0A)
                FileHandle.standardOutput.write(encoded)
                Darwin.exit(0)
            }
            Darwin.exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = GridFixtureAppDelegate(config: config)
        app.delegate = delegate
        app.run()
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

    private enum ConfigParseError: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text):
                return text
            }
        }
    }

    private static func parseConfiguration(_ args: [String]) throws -> GridFixtureConfiguration {
        var scratchDirURL: URL?
        var eventsLogURL: URL?
        var readyFileURL: URL?
        var stateFileURL: URL?
        var draftText = GridFixtureConfiguration.defaultUncommittedDraft
        var windowX: Double?
        var windowY: Double?
        var autoQuitSeconds: Double?
        var keepFrontmost = false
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
            case "--events-log", "--events-jsonl":
                eventsLogURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--ready-file":
                readyFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--state-file":
                stateFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--draft-text":
                draftText = try nextValue(for: arg)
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
            case "--dry-run-config":
                dryRunConfig = true
            default:
                // Ignore macOS LaunchServices / Bundle arguments such as -NSDocumentRevisionsDebugMode or -psn_*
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

        let resolvedBaseDir = scratchDirURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-grid-fixture-\(Darwin.getpid())", isDirectory: true)
            .standardizedFileURL

        let resolvedEventsURL = eventsLogURL ?? resolvedBaseDir
            .appendingPathComponent("grid-events.jsonl", isDirectory: false)
        let resolvedReadyURL = readyFileURL ?? scratchDirURL?
            .appendingPathComponent("grid-ready.json", isDirectory: false)
        let resolvedStateURL = stateFileURL ?? scratchDirURL?
            .appendingPathComponent("grid-state.json", isDirectory: false)

        let originPt: CGPoint?
        if let windowX, let windowY {
            originPt = CGPoint(x: windowX, y: windowY)
        } else if windowX != nil || windowY != nil {
            throw ConfigParseError.message("Both --window-x and --window-y must be provided together")
        } else {
            originPt = nil
        }

        return GridFixtureConfiguration(
            scratchDirURL: scratchDirURL,
            eventsLogURL: resolvedEventsURL,
            readyFileURL: resolvedReadyURL,
            stateFileURL: resolvedStateURL,
            initialDraftText: draftText,
            initialQuartzOrigin: originPt,
            autoQuitSeconds: autoQuitSeconds,
            keepFrontmost: keepFrontmost,
            dryRunConfig: dryRunConfig
        )
    }

    private static let usageText = """
    Usage:
      SkydiveGridFixture [--scratch-dir <dir>] [--events-log <path>] [--ready-file <path>] [--state-file <path>] [--draft-text "編集中ドラフト"] [--window-x <pt> --window-y <pt>] [--auto-quit-seconds <sec>]

    Renders 6 refusesFirstResponder buttons (Step 1..6), a T4a drag surface, and a focused editable NSTextView
    pre-populated with uncommitted "編集中ドラフト" and a blinking caret. Writes mach_continuous_time() click records
    to <scratch-dir>/grid-events.jsonl.
    """
}
