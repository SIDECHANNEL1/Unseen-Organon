import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ObjectiveC

// MARK: - Monotonic Clock, SHA-256 & Global Top-Left Quartz Geometry

private enum EditorFixtureClock {
    static func nowTicks() -> UInt64 {
        Darwin.mach_continuous_time()
    }
}

private enum EditorFixtureQuartzGeometry {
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

private enum EditorFixtureDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    static func attributedRunsSHA256(for textStorage: NSTextStorage?) -> String {
        guard let storage = textStorage else {
            return sha256Hex(Data("empty-storage".utf8))
        }
        let length = storage.length
        guard length > 0 else {
            return sha256Hex(Data("len=0".utf8))
        }

        var parts: [String] = ["len=\(length)"]
        storage.enumerateAttributes(
            in: NSRange(location: 0, length: length),
            options: [.longestEffectiveRangeNotRequired]
        ) { attrs, range, _ in
            let fontDesc: String
            if let font = attrs[.font] as? NSFont {
                fontDesc = "\(font.fontName):\(String(format: "%.2f", Double(font.pointSize)))"
            } else {
                fontDesc = "nil"
            }

            let fgDesc = describeColor(attrs[.foregroundColor] as? NSColor)
            let bgDesc = describeColor(attrs[.backgroundColor] as? NSColor)
            let underline = (attrs[.underlineStyle] as? NSNumber)?.intValue ?? 0
            let strike = (attrs[.strikethroughStyle] as? NSNumber)?.intValue ?? 0
            let marked = (attrs[.markedClauseSegment] as? NSNumber)?.intValue ?? -1

            parts.append(
                "r(\(range.location),\(range.length))|f=\(fontDesc)|fg=\(fgDesc)|bg=\(bgDesc)|u=\(underline)|s=\(strike)|m=\(marked)"
            )
        }

        return sha256Hex(Data(parts.joined(separator: ";").utf8))
    }

    private static func describeColor(_ color: NSColor?) -> String {
        guard let color, let srgb = color.usingColorSpace(.sRGB) else {
            return "nil"
        }
        let r = Int((srgb.redComponent * 255.0).rounded())
        let g = Int((srgb.greenComponent * 255.0).rounded())
        let b = Int((srgb.blueComponent * 255.0).rounded())
        let a = Int((srgb.alphaComponent * 255.0).rounded())
        return "\(r),\(g),\(b),\(a)"
    }
}

// MARK: - Serializable State DTOs

private struct EditorRectDTO: Codable, Equatable {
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

private struct EditorFixtureStateSnapshot: Codable, Equatable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: EditorRectDTO
    var headingTargetRectQuartzPt: EditorRectDTO
    var formatBadgeRectQuartzPt: EditorRectDTO
    var metadataCardRectQuartzPt: EditorRectDTO
    var swatchPreviewAnchorRectQuartzPt: EditorRectDTO
    var draftTextViewQuartzPt: EditorRectDTO
    var isApplicationActive: Bool
    var didResignActiveCount: Int
    var otherExternalAppBecameActive: Bool
    var isKeyWindow: Bool
    var resignKeyCount: Int
    var firstResponderIsDraftTextView: Bool
    var draftText: String
    var expectedDraftText: String
    var caretLocationUTF16: Int
    var caretLengthUTF16: Int
    var documentBytesSHA256: String
    var attributedRunsSHA256: String
    var initialDocumentBytesSHA256: String
    var initialAttributedRunsSHA256: String
    var undoCount: Int
    var mutationCount: Int
    var recordedAtContinuousTicks: UInt64
}

private struct EditorFixtureConfiguration {
    static let defaultUncommittedDraft = "下書きテスト"

    var scratchDirURL: URL?
    var readyFileURL: URL?
    var stateFileURL: URL
    var initialDraftText: String = defaultUncommittedDraft
    var initialQuartzOrigin: CGPoint?
    var allowedCompanionPID: Int32?
    var autoQuitSeconds: Double?
    var dryRunConfig: Bool = false
}

private struct EditorFixtureDryRunConfigDTO: Codable, Equatable {
    var initialDraftText: String
    var initialDraftUTF16Length: Int
    var anchorCount: Int
}

// MARK: - Non-Focusing Header / Card Target Anchor Views

@MainActor
private final class EditorTargetAnchorCardView: NSView {
    private let anchorTitle: String

    init(
        title: String,
        subtitle: String,
        identifier: String,
        accentColor: NSColor
    ) {
        self.anchorTitle = title
        super.init(frame: .zero)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0).cgColor
        self.layer?.borderColor = accentColor.cgColor
        self.layer?.borderWidth = 1.25
        self.layer?.cornerRadius = 6.0
        self.translatesAutoresizingMaskIntoConstraints = false

        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.group)
        self.setAccessibilityTitle(title)
        self.setAccessibilityLabel("\(title) — \(subtitle)")
        self.setAccessibilityIdentifier(identifier)

        let titleField = NSTextField(labelWithString: title)
        titleField.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setAccessibilityElement(false)

        let subtitleField = NSTextField(labelWithString: subtitle)
        subtitleField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        subtitleField.textColor = NSColor(srgbRed: 0.604, green: 0.690, blue: 0.769, alpha: 1.0)
        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.setAccessibilityElement(false)

        addSubview(titleField)
        addSubview(subtitleField)

        NSLayoutConstraint.activate([
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 3),
            subtitleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            subtitleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            subtitleField.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func accessibilityTitle() -> String? {
        anchorTitle
    }
}

private enum EditorNonCooperativeActivator {
    static let nonCooperativeOptions: UInt = (1 << 0) | (1 << 1)

    @MainActor
    static func activateCurrentProcess(app: NSApplication) {
        let runApp = NSRunningApplication.current
        let sel = NSSelectorFromString("activateWithOptions:")
        if runApp.responds(to: sel), let imp = runApp.method(for: sel) {
            typealias Fn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt) -> Bool
            let fn = unsafeBitCast(imp, to: Fn.self)
            _ = fn(Unmanaged.passUnretained(runApp).toOpaque(), sel, nonCooperativeOptions)
        }
        let appSel = NSSelectorFromString("activateIgnoringOtherApps:")
        if app.responds(to: appSel), let appImp = app.method(for: appSel) {
            typealias AppFn = @convention(c) (UnsafeMutableRawPointer, Selector, Bool) -> Void
            let fn = unsafeBitCast(appImp, to: AppFn.self)
            fn(Unmanaged.passUnretained(app).toOpaque(), appSel, true)
        } else {
            app.activate()
        }
    }
}

// MARK: - AppKit Controller

@MainActor
private final class EditorFixtureAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextViewDelegate {
    private let config: EditorFixtureConfiguration
    private let encoder: JSONEncoder

    private var window: NSWindow!
    private var headingAnchorView: EditorTargetAnchorCardView!
    private var formatBadgeAnchorView: EditorTargetAnchorCardView!
    private var metadataCardAnchorView: EditorTargetAnchorCardView!
    private var swatchPreviewAnchorView: EditorTargetAnchorCardView!
    private var draftScrollView: NSScrollView!
    private var draftTextView: NSTextView!

    private var isMonitoringArmed: Bool = false
    private var didResignActiveCount: Int = 0
    private var otherExternalAppBecameActive: Bool = false
    private var resignKeyCount: Int = 0
    private var undoCount: Int = 0
    private var mutationCount: Int = 0
    private var flushSequence: Int = 0

    private var initialDocumentBytesSHA256: String = ""
    private var initialAttributedRunsSHA256: String = ""

    private var signalSources: [DispatchSourceSignal] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var undoObservers: [NSObjectProtocol] = []
    private var isShuttingDown: Bool = false

    init(config: EditorFixtureConfiguration) {
        self.config = config
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = jsonEncoder
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        buildWindowHierarchy()

        window.contentView?.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        EditorNonCooperativeActivator.activateCurrentProcess(app: NSApp)
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(draftTextView)

        let utf16Length = (draftTextView.string as NSString).length
        draftTextView.setSelectedRange(NSRange(location: utf16Length, length: 0))
        draftTextView.undoManager?.removeAllActions()
        window.displayIfNeeded()

        initialDocumentBytesSHA256 = EditorFixtureDigest.sha256Hex(Data(draftTextView.string.utf8))
        initialAttributedRunsSHA256 = EditorFixtureDigest.attributedRunsSHA256(for: draftTextView.textStorage)

        installWorkspaceAndUndoMonitors()

        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.publishReadinessWhenCommittedAndFocused(remainingChecks: 35)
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

    private func publishReadinessWhenCommittedAndFocused(remainingChecks: Int) {
        guard window != nil else { return }

        let selfPID = Darwin.getpid()
        if !NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != selfPID {
            EditorNonCooperativeActivator.activateCurrentProcess(app: NSApp)
        }
        if !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        if window.firstResponder !== draftTextView {
            _ = window.makeFirstResponder(draftTextView)
        }
        let expectedCaret = (config.initialDraftText as NSString).length
        if draftTextView.selectedRange() != NSRange(location: expectedCaret, length: 0) {
            draftTextView.setSelectedRange(NSRange(location: expectedCaret, length: 0))
        }

        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let winID = UInt32(max(0, window.windowNumber))
        let readyOnScreen = Self.isWindowCommittedOnScreen(windowID: winID)
        let focusSettled = NSApp.isActive && window.isKeyWindow && (window.firstResponder === draftTextView)

        if (!readyOnScreen || !focusSettled) && remainingChecks > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(12)) { [weak self] in
                MainActor.assumeIsolated {
                    self?.publishReadinessWhenCommittedAndFocused(remainingChecks: remainingChecks - 1)
                }
            }
            return
        }

        // Reset counters right at readiness commit so pre-ready startup transitions are never counted.
        didResignActiveCount = 0
        otherExternalAppBecameActive = false
        resignKeyCount = 0
        undoCount = 0
        mutationCount = 0
        initialDocumentBytesSHA256 = EditorFixtureDigest.sha256Hex(Data(draftTextView.string.utf8))
        initialAttributedRunsSHA256 = EditorFixtureDigest.attributedRunsSHA256(for: draftTextView.textStorage)
        isMonitoringArmed = true

        let snapshot = captureStateSnapshot(status: "ready")
        if let readyFileURL = config.readyFileURL {
            writeSnapshotAtomically(snapshot, to: readyFileURL)
        }
        writeSnapshotAtomically(snapshot, to: config.stateFileURL)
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

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        teardownMonitors()
        if window != nil {
            writeSnapshotAtomically(captureStateSnapshot(status: "terminated"), to: config.stateFileURL)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationDidResignActive(_ notification: Notification) {
        guard isMonitoringArmed, !isShuttingDown else { return }
        didResignActiveCount += 1
        persistLiveState(status: "running")
    }

    func windowDidResignKey(_ notification: Notification) {
        guard isMonitoringArmed, !isShuttingDown else { return }
        resignKeyCount += 1
        persistLiveState(status: "running")
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard isMonitoringArmed, !isShuttingDown else { return }
        persistLiveState(status: "running")
    }

    func textDidChange(_ notification: Notification) {
        guard isMonitoringArmed, !isShuttingDown else { return }
        mutationCount += 1
        persistLiveState(status: "running")
    }

    private func installWorkspaceAndUndoMonitors() {
        let selfPID = Darwin.getpid()
        let allowedCompanion = config.allowedCompanionPID
        let wsCenter = NSWorkspace.shared.notificationCenter

        let actToken = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let activatedPID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.isMonitoringArmed, !self.isShuttingDown else { return }
                if let activatedPID, activatedPID != selfPID, activatedPID != allowedCompanion {
                    self.otherExternalAppBecameActive = true
                    self.persistLiveState(status: "running")
                }
            }
        }
        workspaceObservers.append(actToken)

        if let undoMgr = draftTextView.undoManager {
            let undoToken = NotificationCenter.default.addObserver(
                forName: .NSUndoManagerDidCloseUndoGroup,
                object: undoMgr,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isMonitoringArmed, !self.isShuttingDown else { return }
                    self.undoCount += 1
                    self.persistLiveState(status: "running")
                }
            }
            undoObservers.append(undoToken)
        }
    }

    private func teardownMonitors() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()

        for token in undoObservers {
            NotificationCenter.default.removeObserver(token)
        }
        undoObservers.removeAll()
    }

    // MARK: - Window & 4-Anchor + Focused Draft NSTextView Hierarchy

    private func buildWindowHierarchy() {
        let windowWidth: CGFloat = 640
        let windowHeight: CGFloat = 430
        let primaryBounds = CGDisplayBounds(CGMainDisplayID())

        let initialQuartzRect: CGRect
        if let customOrigin = config.initialQuartzOrigin {
            initialQuartzRect = CGRect(x: customOrigin.x, y: customOrigin.y, width: windowWidth, height: windowHeight)
        } else {
            let centeredX = max(40.0, (primaryBounds.width - windowWidth) * 0.5)
            let lowerHalfY = max(230.0, primaryBounds.height * 0.38)
            initialQuartzRect = CGRect(x: centeredX, y: lowerHalfY, width: windowWidth, height: windowHeight)
        }

        let appKitFrame = EditorFixtureQuartzGeometry.appKitRect(fromQuartz: initialQuartzRect)
        let plainWindow = NSWindow(
            contentRect: appKitFrame,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        plainWindow.title = "SkydiveEditorFixture"
        plainWindow.isReleasedWhenClosed = false
        plainWindow.hidesOnDeactivate = false
        // Explicitly below SkydiveOverlayWindow (.statusBar == 25) and SkydiveHUDPanel (.statusBar + 1 == 26),
        // while remaining above normal background desktop windows during live T3 trials.
        plainWindow.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        plainWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        plainWindow.backgroundColor = NSColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0)
        plainWindow.delegate = self
        self.window = plainWindow

        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0).cgColor
        plainWindow.contentView = rootView

        let outerStack = NSStackView()
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 28
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(outerStack)

        // Row 1: headingTargetRectQuartzPt (.circle) & formatBadgeRectQuartzPt (.arrow + .label)
        let row1 = NSStackView()
        row1.orientation = .horizontal
        row1.distribution = .fillEqually
        row1.spacing = 32
        row1.translatesAutoresizingMaskIntoConstraints = false

        let headingCard = EditorTargetAnchorCardView(
            title: "見出し: 四半期レビュー",
            subtitle: "Anchor 1 (Circle Target)",
            identifier: "editor-anchor-heading",
            accentColor: NSColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0)
        )
        let formatBadgeCard = EditorTargetAnchorCardView(
            title: "書式バッジ: Markdown UTF-8",
            subtitle: "Anchor 2 (Arrow + Label Target)",
            identifier: "editor-anchor-format-badge",
            accentColor: NSColor(srgbRed: 0.961, green: 0.725, blue: 0.259, alpha: 1.0)
        )
        NSLayoutConstraint.activate([
            headingCard.heightAnchor.constraint(equalToConstant: 56),
            formatBadgeCard.heightAnchor.constraint(equalToConstant: 56)
        ])
        row1.addArrangedSubview(headingCard)
        row1.addArrangedSubview(formatBadgeCard)
        outerStack.addArrangedSubview(row1)
        row1.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        // Row 2: metadataCardRectQuartzPt (.box) & swatchPreviewAnchorRectQuartzPt (.colorSwatch)
        let row2 = NSStackView()
        row2.orientation = .horizontal
        row2.distribution = .fillEqually
        row2.spacing = 32
        row2.translatesAutoresizingMaskIntoConstraints = false

        let metadataCard = EditorTargetAnchorCardView(
            title: "メタデータ: 未保存ドラフト",
            subtitle: "Anchor 3 (Box Target)",
            identifier: "editor-anchor-metadata-card",
            accentColor: NSColor(srgbRed: 0.141, green: 0.204, blue: 0.278, alpha: 1.0)
        )
        let swatchAnchorCard = EditorTargetAnchorCardView(
            title: "配色プレビュー基準枠",
            subtitle: "Anchor 4 (#38d9f5 on #151f2b)",
            identifier: "editor-anchor-swatch-preview",
            accentColor: NSColor(srgbRed: 1.0, green: 0.361, blue: 0.541, alpha: 1.0)
        )
        NSLayoutConstraint.activate([
            metadataCard.heightAnchor.constraint(equalToConstant: 56),
            swatchAnchorCard.heightAnchor.constraint(equalToConstant: 56)
        ])
        row2.addArrangedSubview(metadataCard)
        row2.addArrangedSubview(swatchAnchorCard)
        outerStack.addArrangedSubview(row2)
        row2.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        self.headingAnchorView = headingCard
        self.formatBadgeAnchorView = formatBadgeCard
        self.metadataCardAnchorView = metadataCard
        self.swatchPreviewAnchorView = swatchAnchorCard

        // Row 3: Focused editable NSTextView containing uncommitted "下書きテスト" with blinking caret at (6, 0)
        let scrollView = NSScrollView(frame: .zero)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .lineBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0)

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(containerSize: NSSize(width: windowWidth - 48, height: 10_000))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)

        let textView = NSTextView(
            frame: NSRect(x: 0, y: 0, width: windowWidth - 48, height: 132),
            textContainer: textContainer
        )
        textView.minSize = NSSize(width: 0, height: 132)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0)
        textView.textColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        textView.insertionPointColor = NSColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0)
        textView.font = NSFont.systemFont(ofSize: 16, weight: .regular)
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: 16, weight: .regular),
            .foregroundColor: NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        ]
        textView.string = config.initialDraftText
        textView.delegate = self
        textView.setAccessibilityLabel("未確定ドラフトエディタ")
        textView.setAccessibilityIdentifier("editor-draft-text-view")

        scrollView.documentView = textView
        NSLayoutConstraint.activate([
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 140)
        ])
        outerStack.addArrangedSubview(scrollView)
        scrollView.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        self.draftScrollView = scrollView
        self.draftTextView = textView

        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 24),
            outerStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 24),
            outerStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -24),
            outerStack.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -20)
        ])
    }

    // MARK: - Snapshot & SIGUSR1 Flush

    private func quartzRect(for view: NSView) -> CGRect {
        let inWindow = view.convert(view.bounds, to: nil)
        let inAppKitScreen = window.convertToScreen(inWindow)
        return EditorFixtureQuartzGeometry.quartzRect(fromAppKit: inAppKitScreen)
    }

    private func captureStateSnapshot(status: String) -> EditorFixtureStateSnapshot {
        let currentText = draftTextView.string
        let selectedRange = draftTextView.selectedRange()
        let docSHA = EditorFixtureDigest.sha256Hex(Data(currentText.utf8))
        let attrSHA = EditorFixtureDigest.attributedRunsSHA256(for: draftTextView.textStorage)

        return EditorFixtureStateSnapshot(
            status: status,
            pid: Darwin.getpid(),
            windowID: UInt32(max(0, window.windowNumber)),
            flushSequence: flushSequence,
            windowFrameQuartzPt: EditorRectDTO(EditorFixtureQuartzGeometry.quartzRect(fromAppKit: window.frame)),
            headingTargetRectQuartzPt: EditorRectDTO(quartzRect(for: headingAnchorView)),
            formatBadgeRectQuartzPt: EditorRectDTO(quartzRect(for: formatBadgeAnchorView)),
            metadataCardRectQuartzPt: EditorRectDTO(quartzRect(for: metadataCardAnchorView)),
            swatchPreviewAnchorRectQuartzPt: EditorRectDTO(quartzRect(for: swatchPreviewAnchorView)),
            draftTextViewQuartzPt: EditorRectDTO(quartzRect(for: draftScrollView)),
            isApplicationActive: NSApp.isActive,
            didResignActiveCount: didResignActiveCount,
            otherExternalAppBecameActive: otherExternalAppBecameActive,
            isKeyWindow: window.isKeyWindow,
            resignKeyCount: resignKeyCount,
            firstResponderIsDraftTextView: window.firstResponder === draftTextView,
            draftText: currentText,
            expectedDraftText: config.initialDraftText,
            caretLocationUTF16: selectedRange.location,
            caretLengthUTF16: selectedRange.length,
            documentBytesSHA256: docSHA,
            attributedRunsSHA256: attrSHA,
            initialDocumentBytesSHA256: initialDocumentBytesSHA256,
            initialAttributedRunsSHA256: initialAttributedRunsSHA256,
            undoCount: undoCount,
            mutationCount: mutationCount,
            recordedAtContinuousTicks: EditorFixtureClock.nowTicks()
        )
    }

    private func persistLiveState(status: String) {
        guard window != nil else { return }
        writeSnapshotAtomically(captureStateSnapshot(status: status), to: config.stateFileURL)
    }

    private func handleSIGUSR1Flush() {
        flushSequence += 1
        persistLiveState(status: "flushed")
    }

    private func flushFinalStateAndTerminate() {
        isShuttingDown = true
        teardownMonitors()
        flushSequence += 1
        persistLiveState(status: "terminating")
        NSApp.terminate(nil)
    }

    private func writeSnapshotAtomically(_ snapshot: EditorFixtureStateSnapshot, to fileURL: URL) {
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

// MARK: - Entry Point

@main
enum EditorFixtureMain {
    @MainActor
    static func main() {
        unblockInheritedSignals()
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            FileHandle.standardOutput.write(Data((usageText + "\n").utf8))
            Darwin.exit(0)
        }

        let config: EditorFixtureConfiguration
        do {
            config = try parseConfiguration(args)
        } catch {
            FileHandle.standardError.write(Data("SkydiveEditorFixture error: \(error)\n".utf8))
            Darwin.exit(64)
        }

        if config.dryRunConfig {
            let dto = EditorFixtureDryRunConfigDTO(
                initialDraftText: config.initialDraftText,
                initialDraftUTF16Length: (config.initialDraftText as NSString).length,
                anchorCount: 4
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if var data = try? encoder.encode(dto) {
                data.append(0x0A)
                FileHandle.standardOutput.write(data)
                Darwin.exit(0)
            }
            Darwin.exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = EditorFixtureAppDelegate(config: config)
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

    private static func parseConfiguration(_ args: [String]) throws -> EditorFixtureConfiguration {
        var scratchDirURL: URL?
        var readyFileURL: URL?
        var stateFileURL: URL?
        var draftText = EditorFixtureConfiguration.defaultUncommittedDraft
        var windowX: Double?
        var windowY: Double?
        var allowedCompanionPID: Int32?
        var autoQuitSeconds: Double?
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
            case "--allowed-companion-pid":
                let raw = try nextValue(for: arg)
                guard let pid = Int32(raw), pid > 0 else {
                    throw ConfigParseError.message("Invalid positive PID for --allowed-companion-pid '\(raw)'")
                }
                allowedCompanionPID = pid
            case "--auto-quit-seconds":
                let raw = try nextValue(for: arg)
                guard let val = Double(raw), val.isFinite, val > 0 else {
                    throw ConfigParseError.message("Invalid positive --auto-quit-seconds '\(raw)'")
                }
                autoQuitSeconds = val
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
            .appendingPathComponent("skydive-editor-fixture-\(Darwin.getpid())", isDirectory: true)
            .standardizedFileURL

        let resolvedReadyURL = readyFileURL ?? scratchDirURL?.appendingPathComponent("editor-ready.json", isDirectory: false)
        let resolvedStateURL = stateFileURL ?? baseDir.appendingPathComponent("editor-state.json", isDirectory: false)

        let originPt: CGPoint?
        if let windowX, let windowY {
            originPt = CGPoint(x: windowX, y: windowY)
        } else if windowX != nil || windowY != nil {
            throw ConfigParseError.message("Both --window-x and --window-y must be provided together")
        } else {
            originPt = nil
        }

        return EditorFixtureConfiguration(
            scratchDirURL: scratchDirURL,
            readyFileURL: resolvedReadyURL,
            stateFileURL: resolvedStateURL,
            initialDraftText: draftText,
            initialQuartzOrigin: originPt,
            allowedCompanionPID: allowedCompanionPID,
            autoQuitSeconds: autoQuitSeconds,
            dryRunConfig: dryRunConfig
        )
    }

    private static let usageText = """
    Usage:
      SkydiveEditorFixture [--scratch-dir <dir>] [--ready-file <path>] [--state-file <path>] [--draft-text "下書きテスト"] [--allowed-companion-pid <pid>] [--window-x <pt> --window-y <pt>] [--auto-quit-seconds <sec>]
    """
}
