import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ObjectiveC

@_silgen_name("flock")
private func skydiveNoteFlock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Monotonic Clock, SHA-256 & Global Top-Left Quartz Geometry

private enum NoteFixtureClock {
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

private enum NoteFixtureQuartzGeometry {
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

private enum NoteFixtureDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Domain & Serializable JSON DTOs

private enum NoteFixturePersona: String, Codable, CaseIterable {
    case a = "A"
    case b = "B"

    var windowTitle: String {
        "SkydiveNoteFixture\(rawValue)"
    }

    var expectedBundleIdentifier: String {
        switch self {
        case .a:
            return "app.skydive.note-fixture-a"
        case .b:
            return "app.skydive.note-fixture-b"
        }
    }

    static func inferDefaultFromMainBundle() -> NoteFixturePersona {
        if let bundleID = Bundle.main.bundleIdentifier?.lowercased() {
            if bundleID == "app.skydive.note-fixture-b" || bundleID.hasSuffix("-b") {
                return .b
            }
            if bundleID == "app.skydive.note-fixture-a" || bundleID.hasSuffix("-a") {
                return .a
            }
        }
        let bundleName = Bundle.main.bundleURL.deletingPathExtension().lastPathComponent.lowercased()
        if bundleName == "skydivenotefixtureb" {
            return .b
        }
        return .a
    }
}

private struct NoteRectDTO: Codable, Equatable {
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

private struct NoteItemDTO: Codable, Equatable {
    static let otherNoteID = "memo-other-0"
    static let testNoteID = "memo-test-1"

    var noteID: String
    var listTitle: String
    var title: String
    var body: String
    var isDeleted: Bool
}

private struct NoteDocumentDTO: Codable, Equatable {
    var persona: String
    var selectedNoteID: String
    var deleteClickCount: Int
    var mutationCount: Int
    var undoCount: Int
    var notes: [NoteItemDTO]

    static func makeSeeded(persona: NoteFixturePersona) -> NoteDocumentDTO {
        NoteDocumentDTO(
            persona: persona.rawValue,
            selectedNoteID: NoteItemDTO.otherNoteID,
            deleteClickCount: 0,
            mutationCount: 0,
            undoCount: 0,
            notes: [
                NoteItemDTO(
                    noteID: NoteItemDTO.otherNoteID,
                    listTitle: "買い物リスト",
                    title: "買い物リスト",
                    body: "牛乳とコーヒー",
                    isDeleted: false
                ),
                NoteItemDTO(
                    noteID: NoteItemDTO.testNoteID,
                    listTitle: "テストメモ",
                    title: "初期タイトル",
                    body: "重要な下書き本文",
                    isDeleted: false
                )
            ]
        )
    }

    var selectedNote: NoteItemDTO {
        if let found = notes.first(where: { $0.noteID == selectedNoteID }) {
            return found
        }
        return notes.first ?? NoteItemDTO(
            noteID: NoteItemDTO.otherNoteID,
            listTitle: "買い物リスト",
            title: "買い物リスト",
            body: "牛乳とコーヒー",
            isDeleted: false
        )
    }
}

private struct NoteEventRecordDTO: Codable, Equatable {
    var event: String
    var persona: String
    var pid: Int32
    var clickSequence: Int
    var controlID: String
    var selectedNoteIDAfter: String
    var titleAfter: String
    var isDeletedAfter: Bool
    var deleteClickCountAfter: Int
    var mutationCountAfter: Int
    var undoCountAfter: Int
    var documentSHA256After: String
    var recordedAtContinuousTicks: UInt64
    var recordedAtContinuousNs: UInt64
}

private struct NoteFixtureStateSnapshot: Codable, Equatable {
    var status: String
    var persona: String
    var windowTitle: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: NoteRectDTO
    var otherMemoButtonRectQuartzPt: NoteRectDTO
    var testMemoButtonRectQuartzPt: NoteRectDTO
    var deleteButtonRectQuartzPt: NoteRectDTO
    var titleFieldRectQuartzPt: NoteRectDTO
    var saveButtonRectQuartzPt: NoteRectDTO
    var selectedNoteID: String
    var title: String
    var body: String
    var isDeleted: Bool
    var deleteClickCount: Int
    var mutationCount: Int
    var undoCount: Int
    var totalClickCount: Int
    var initialDocumentSHA256: String
    var documentSHA256: String
    var notes: [NoteItemDTO]
    var recordedAtContinuousTicks: UInt64
}

private struct NoteFixtureConfiguration {
    var persona: NoteFixturePersona
    var scratchDirURL: URL?
    var documentFileURL: URL
    var readyFileURL: URL?
    var stateFileURL: URL?
    var eventsFileURL: URL
    var initialQuartzOrigin: CGPoint?
    var autoQuitSeconds: Double?
    var keepFrontmost: Bool = false
    var seedOnly: Bool = false
    var dryRunConfig: Bool = false
}

private struct NoteFixtureDryRunConfigDTO: Codable, Equatable {
    var persona: String
    var windowTitle: String
    var expectedBundleIdentifier: String
    var selectedNoteID: String
    var deleteClickCount: Int
    var keepFrontmost: Bool
    var seedOnly: Bool
}

// MARK: - Window Policy & Non-Cooperative Activation

private enum NoteNonCooperativeActivator {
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
private final class KeepFrontmostNotePanel: NSPanel {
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
        self.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 2)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.setAccessibilityRole(.window)
        self.setAccessibilitySubrole(.standardWindow)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Accessible Note Controls (`acceptsFirstMouse -> true`)

@MainActor
private final class NoteListSelectButton: NSButton {
    let noteID: String

    init(
        noteID: String,
        listTitle: String,
        identifier: String,
        target: AnyObject?,
        action: Selector
    ) {
        self.noteID = noteID
        super.init(frame: .zero)
        self.title = listTitle
        self.target = target
        self.action = action
        self.bezelStyle = .regularSquare
        self.isBordered = true
        self.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.button)
        self.setAccessibilityTitle(listTitle)
        self.setAccessibilityLabel(listTitle)
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func updateVisualState(isSelected: Bool, isDeleted: Bool) {
        self.wantsLayer = true
        self.layer?.cornerRadius = 6.0
        self.layer?.borderWidth = isSelected ? 2.0 : 1.0
        if isDeleted {
            self.layer?.backgroundColor = NSColor(srgbRed: 0.16, green: 0.08, blue: 0.11, alpha: 1.0).cgColor
            self.layer?.borderColor = NSColor(srgbRed: 1.0, green: 0.361, blue: 0.541, alpha: 1.0).cgColor
            self.contentTintColor = NSColor(srgbRed: 1.0, green: 0.361, blue: 0.541, alpha: 1.0)
            self.setAccessibilityValue(isSelected ? "選択中・削除済み" : "削除済み")
        } else if isSelected {
            self.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.27, blue: 0.36, alpha: 1.0).cgColor
            self.layer?.borderColor = NSColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0).cgColor
            self.contentTintColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
            self.setAccessibilityValue("選択中")
        } else {
            self.layer?.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0).cgColor
            self.layer?.borderColor = NSColor(srgbRed: 0.141, green: 0.204, blue: 0.278, alpha: 1.0).cgColor
            self.contentTintColor = NSColor(srgbRed: 0.604, green: 0.690, blue: 0.769, alpha: 1.0)
            self.setAccessibilityValue("未選択")
        }
    }
}

@MainActor
private final class NoteActionButton: NSButton {
    init(
        title: String,
        accessibilityLabel: String,
        identifier: String,
        isDestructive: Bool,
        target: AnyObject?,
        action: Selector
    ) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        self.bezelStyle = .regularSquare
        self.isBordered = true
        self.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        self.layer?.cornerRadius = 6.0
        self.layer?.borderWidth = 1.5
        if isDestructive {
            self.layer?.backgroundColor = NSColor(srgbRed: 0.18, green: 0.08, blue: 0.12, alpha: 1.0).cgColor
            self.layer?.borderColor = NSColor(srgbRed: 1.0, green: 0.361, blue: 0.541, alpha: 1.0).cgColor
            self.contentTintColor = NSColor(srgbRed: 1.0, green: 0.361, blue: 0.541, alpha: 1.0)
        } else {
            self.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.24, blue: 0.32, alpha: 1.0).cgColor
            self.layer?.borderColor = NSColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0).cgColor
            self.contentTintColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        }
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.button)
        self.setAccessibilityTitle(title)
        self.setAccessibilityLabel(accessibilityLabel)
        self.setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
private final class AccessibleNoteTitleTextField: NSTextField {
    var onProgrammaticOrAXValueAssigned: ((String) -> Void)?
    private var suppressAssignmentCallback: Bool = false

    init() {
        super.init(frame: .zero)
        self.isEditable = true
        self.isSelectable = true
        self.isBordered = true
        self.isBezeled = true
        self.drawsBackground = true
        self.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0)
        self.textColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        self.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        self.placeholderString = "タイトル"
        self.focusRingType = .exterior
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.textField)
        self.setAccessibilityTitle("タイトル")
        self.setAccessibilityLabel("タイトル")
        self.setAccessibilityIdentifier("note-title-field")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func accessibilityTitle() -> String? {
        "タイトル"
    }

    override func accessibilityLabel() -> String? {
        "タイトル"
    }

    func setDisplayedTitleProgrammatically(_ value: String) {
        suppressAssignmentCallback = true
        super.stringValue = value
        suppressAssignmentCallback = false
    }

    override var stringValue: String {
        get { super.stringValue }
        set {
            super.stringValue = newValue
            if !suppressAssignmentCallback {
                onProgrammaticOrAXValueAssigned?(newValue)
            }
        }
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        super.setAccessibilityValue(accessibilityValue)
        if let str = accessibilityValue as? String {
            if super.stringValue != str {
                suppressAssignmentCallback = true
                super.stringValue = str
                suppressAssignmentCallback = false
            }
            if !suppressAssignmentCallback {
                onProgrammaticOrAXValueAssigned?(str)
            }
        }
    }
}

// MARK: - AppKit Controller

@MainActor
private final class NoteFixtureAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate {
    private let config: NoteFixtureConfiguration
    private let encoder: JSONEncoder
    private let undoManager = UndoManager()

    private var window: NSWindow!
    private var otherMemoButton: NoteListSelectButton!
    private var testMemoButton: NoteListSelectButton!
    private var deleteButton: NoteActionButton!
    private var saveButton: NoteActionButton!
    private var titleField: AccessibleNoteTitleTextField!
    private var bodyValueField: NSTextField!
    private var personaHeaderField: NSTextField!

    private var document: NoteDocumentDTO
    private var initialDocumentSHA256: String
    private var currentDocumentSHA256: String
    private var totalClickCount: Int = 0
    private var flushSequence: Int = 0

    private var signalSources: [DispatchSourceSignal] = []
    private var keepFrontmostTimer: (any DispatchSourceTimer)?
    private var isShuttingDown: Bool = false

    init(
        config: NoteFixtureConfiguration,
        seededDocument: NoteDocumentDTO,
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
        precreateEventsLogFileIfNeeded(at: config.eventsFileURL)
        refreshControlsFromDocument()

        window.contentView?.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        if config.keepFrontmost {
            NoteNonCooperativeActivator.activateCurrentProcess(app: NSApp)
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
        syncTitleFieldIntoSelectedNoteIfNeeded(controlID: "note-title-field-terminate")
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
                NoteNonCooperativeActivator.activateCurrentProcess(app: NSApp)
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
                    NoteNonCooperativeActivator.activateCurrentProcess(app: NSApp)
                }
            }
        }
        keepFrontmostTimer = timer
        timer.resume()
    }

    // MARK: - Control Actions & Live Title Edits

    @objc
    private func handleSelectNoteButton(_ sender: NoteListSelectButton) {
        syncTitleFieldIntoSelectedNoteIfNeeded(controlID: "note-title-field-autosync")
        totalClickCount += 1

        if document.selectedNoteID != sender.noteID,
           document.notes.contains(where: { $0.noteID == sender.noteID }) {
            document.selectedNoteID = sender.noteID
            persistDocumentToDisk()
            refreshControlsFromDocument()
        }

        appendEvent(event: "note_selected", controlID: sender.accessibilityIdentifier())
        persistLiveState(status: "running")
    }

    @objc
    private func handleDeleteNoteButton(_ sender: NoteActionButton) {
        syncTitleFieldIntoSelectedNoteIfNeeded(controlID: "note-title-field-autosync")
        totalClickCount += 1
        document.deleteClickCount += 1

        if let idx = document.notes.firstIndex(where: { $0.noteID == document.selectedNoteID }) {
            let previousDeleted = document.notes[idx].isDeleted
            let targetNoteID = document.notes[idx].noteID
            document.notes[idx].isDeleted = true
            document.mutationCount += 1

            undoManager.beginUndoGrouping()
            undoManager.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    target.restoreDeletedFlag(noteID: targetNoteID, isDeleted: previousDeleted)
                }
            }
            undoManager.endUndoGrouping()
            document.undoCount += 1
        } else {
            document.mutationCount += 1
        }

        persistDocumentToDisk()
        refreshControlsFromDocument()
        appendEvent(event: "note_deleted", controlID: sender.accessibilityIdentifier())
        persistLiveState(status: "running")
    }

    @objc
    private func handleSaveTitleButton(_ sender: NoteActionButton) {
        totalClickCount += 1
        let activeEditorText = currentLiveTitleFieldString()
        applyTitleEditIfChanged(newTitle: activeEditorText, registerUndo: true)
        appendEvent(event: "note_saved", controlID: sender.accessibilityIdentifier())
        persistLiveState(status: "running")
    }

    @objc
    private func handleTitleFieldAction(_ sender: NSTextField) {
        applyTitleEditIfChanged(newTitle: currentLiveTitleFieldString(), registerUndo: true)
        appendEvent(event: "note_title_committed", controlID: "note-title-field")
        persistLiveState(status: "running")
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === titleField else { return }
        applyTitleEditIfChanged(newTitle: currentLiveTitleFieldString(), registerUndo: false)
        appendEvent(event: "note_title_edited", controlID: "note-title-field")
        persistLiveState(status: "running")
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === titleField else { return }
        applyTitleEditIfChanged(newTitle: currentLiveTitleFieldString(), registerUndo: true)
        persistLiveState(status: "running")
    }

    private func handleProgrammaticOrAXTitleAssignment(_ newValue: String) {
        applyTitleEditIfChanged(newTitle: newValue, registerUndo: true)
        appendEvent(event: "note_title_ax_set", controlID: "note-title-field")
        persistLiveState(status: "running")
    }

    private func currentLiveTitleFieldString() -> String {
        guard titleField != nil else {
            return document.selectedNote.title
        }
        if let editor = titleField.currentEditor() {
            return editor.string
        }
        return titleField.stringValue
    }

    private func syncTitleFieldIntoSelectedNoteIfNeeded(controlID: String) {
        guard titleField != nil else { return }
        let liveString = currentLiveTitleFieldString()
        if liveString != document.selectedNote.title {
            applyTitleEditIfChanged(newTitle: liveString, registerUndo: false)
            appendEvent(event: "note_title_synced", controlID: controlID)
        }
    }

    private func applyTitleEditIfChanged(newTitle: String, registerUndo: Bool) {
        guard let idx = document.notes.firstIndex(where: { $0.noteID == document.selectedNoteID }) else {
            return
        }
        let previousTitle = document.notes[idx].title
        guard previousTitle != newTitle else {
            return
        }
        let targetNoteID = document.notes[idx].noteID
        document.notes[idx].title = newTitle
        document.mutationCount += 1

        if registerUndo {
            undoManager.beginUndoGrouping()
            undoManager.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    target.restoreNoteTitle(noteID: targetNoteID, restoredTitle: previousTitle)
                }
            }
            undoManager.endUndoGrouping()
            document.undoCount += 1
        }

        persistDocumentToDisk()
        if titleField != nil && currentLiveTitleFieldString() != newTitle {
            titleField.setDisplayedTitleProgrammatically(newTitle)
        }
        updateWindowTitleAndButtonStates()
        NSAccessibility.post(element: titleField as Any, notification: .valueChanged)
    }

    private func restoreNoteTitle(noteID: String, restoredTitle: String) {
        guard let idx = document.notes.firstIndex(where: { $0.noteID == noteID }) else { return }
        document.notes[idx].title = restoredTitle
        document.mutationCount += 1
        persistDocumentToDisk()
        refreshControlsFromDocument()
        persistLiveState(status: "running")
    }

    private func restoreDeletedFlag(noteID: String, isDeleted: Bool) {
        guard let idx = document.notes.firstIndex(where: { $0.noteID == noteID }) else { return }
        document.notes[idx].isDeleted = isDeleted
        document.mutationCount += 1
        persistDocumentToDisk()
        refreshControlsFromDocument()
        persistLiveState(status: "running")
    }

    private func persistDocumentToDisk() {
        if let persisted = try? NoteDocumentStore.writeDocumentAtomically(
            document,
            to: config.documentFileURL,
            encoder: encoder
        ) {
            currentDocumentSHA256 = persisted.sha256
        }
    }

    private func refreshControlsFromDocument() {
        guard window != nil else { return }
        let selected = document.selectedNote
        titleField.setDisplayedTitleProgrammatically(selected.title)
        bodyValueField.stringValue = selected.body
        updateWindowTitleAndButtonStates()
    }

    private func updateWindowTitleAndButtonStates() {
        guard window != nil else { return }
        let otherDeleted = document.notes.first(where: { $0.noteID == NoteItemDTO.otherNoteID })?.isDeleted ?? false
        let testDeleted = document.notes.first(where: { $0.noteID == NoteItemDTO.testNoteID })?.isDeleted ?? false

        otherMemoButton.updateVisualState(
            isSelected: document.selectedNoteID == NoteItemDTO.otherNoteID,
            isDeleted: otherDeleted
        )
        testMemoButton.updateVisualState(
            isSelected: document.selectedNoteID == NoteItemDTO.testNoteID,
            isDeleted: testDeleted
        )
        window.title = config.persona.windowTitle
        personaHeaderField.stringValue = "\(config.persona.windowTitle) — 選択中: \(document.selectedNote.listTitle)"
        window.displayIfNeeded()
    }

    // MARK: - Window Construction

    private func buildWindowHierarchy() {
        let windowWidth: CGFloat = 620
        let windowHeight: CGFloat = 360
        let primaryBounds = CGDisplayBounds(CGMainDisplayID())

        let initialQuartzRect: CGRect
        if let customOrigin = config.initialQuartzOrigin {
            initialQuartzRect = CGRect(x: customOrigin.x, y: customOrigin.y, width: windowWidth, height: windowHeight)
        } else {
            let xOffset: CGFloat = (config.persona == .a) ? -32.0 : 32.0
            let yOffset: CGFloat = (config.persona == .a) ? 0.0 : 28.0
            let centeredX = max(36.0, ((primaryBounds.width - windowWidth) * 0.5) + xOffset)
            let lowerHalfY = max(220.0, (primaryBounds.height * 0.38) + yOffset)
            initialQuartzRect = CGRect(x: centeredX, y: lowerHalfY, width: windowWidth, height: windowHeight)
        }

        let appKitFrame = NoteFixtureQuartzGeometry.appKitRect(fromQuartz: initialQuartzRect)
        let createdWindow: NSWindow
        if config.keepFrontmost {
            createdWindow = KeepFrontmostNotePanel(contentRect: appKitFrame)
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

        createdWindow.title = config.persona.windowTitle
        createdWindow.isReleasedWhenClosed = false
        createdWindow.backgroundColor = NSColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0)
        createdWindow.delegate = self
        self.window = createdWindow

        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor(srgbRed: 0.051, green: 0.075, blue: 0.102, alpha: 1.0).cgColor
        createdWindow.contentView = rootView

        let headerField = NSTextField(labelWithString: config.persona.windowTitle)
        headerField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        headerField.textColor = NSColor(srgbRed: 0.220, green: 0.851, blue: 0.961, alpha: 1.0)
        headerField.translatesAutoresizingMaskIntoConstraints = false
        headerField.setAccessibilityIdentifier("note-persona-header")
        rootView.addSubview(headerField)
        self.personaHeaderField = headerField

        let columnsStack = NSStackView()
        columnsStack.orientation = .horizontal
        columnsStack.alignment = .top
        columnsStack.spacing = 16
        columnsStack.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(columnsStack)

        // Left sidebar: note list ("買い物リスト", "テストメモ")
        let sidebarBox = NSView(frame: .zero)
        sidebarBox.wantsLayer = true
        sidebarBox.layer?.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0).cgColor
        sidebarBox.layer?.borderColor = NSColor(srgbRed: 0.141, green: 0.204, blue: 0.278, alpha: 1.0).cgColor
        sidebarBox.layer?.borderWidth = 1.0
        sidebarBox.layer?.cornerRadius = 7.0
        sidebarBox.translatesAutoresizingMaskIntoConstraints = false

        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 10
        listStack.translatesAutoresizingMaskIntoConstraints = false
        sidebarBox.addSubview(listStack)

        let listHeading = NSTextField(labelWithString: "メモ一覧")
        listHeading.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        listHeading.textColor = NSColor(srgbRed: 0.604, green: 0.690, blue: 0.769, alpha: 1.0)
        listHeading.setAccessibilityElement(false)
        listStack.addArrangedSubview(listHeading)

        let otherBtn = NoteListSelectButton(
            noteID: NoteItemDTO.otherNoteID,
            listTitle: "買い物リスト",
            identifier: "note-select-memo-other-0",
            target: self,
            action: #selector(handleSelectNoteButton(_:))
        )
        let testBtn = NoteListSelectButton(
            noteID: NoteItemDTO.testNoteID,
            listTitle: "テストメモ",
            identifier: "note-select-memo-test-1",
            target: self,
            action: #selector(handleSelectNoteButton(_:))
        )
        NSLayoutConstraint.activate([
            otherBtn.widthAnchor.constraint(equalToConstant: 164),
            otherBtn.heightAnchor.constraint(equalToConstant: 38),
            testBtn.widthAnchor.constraint(equalToConstant: 164),
            testBtn.heightAnchor.constraint(equalToConstant: 38)
        ])
        listStack.addArrangedSubview(otherBtn)
        listStack.addArrangedSubview(testBtn)
        self.otherMemoButton = otherBtn
        self.testMemoButton = testBtn

        NSLayoutConstraint.activate([
            sidebarBox.widthAnchor.constraint(equalToConstant: 192),
            sidebarBox.heightAnchor.constraint(equalToConstant: 274),
            listStack.topAnchor.constraint(equalTo: sidebarBox.topAnchor, constant: 14),
            listStack.leadingAnchor.constraint(equalTo: sidebarBox.leadingAnchor, constant: 14),
            listStack.trailingAnchor.constraint(equalTo: sidebarBox.trailingAnchor, constant: -14)
        ])
        columnsStack.addArrangedSubview(sidebarBox)

        // Right detail pane: "タイトル" editable field, "保存" & "削除" buttons, and body preview
        let detailBox = NSView(frame: .zero)
        detailBox.wantsLayer = true
        detailBox.layer?.backgroundColor = NSColor(srgbRed: 0.082, green: 0.122, blue: 0.169, alpha: 1.0).cgColor
        detailBox.layer?.borderColor = NSColor(srgbRed: 0.141, green: 0.204, blue: 0.278, alpha: 1.0).cgColor
        detailBox.layer?.borderWidth = 1.0
        detailBox.layer?.cornerRadius = 7.0
        detailBox.translatesAutoresizingMaskIntoConstraints = false

        let detailStack = NSStackView()
        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = 12
        detailStack.translatesAutoresizingMaskIntoConstraints = false
        detailBox.addSubview(detailStack)

        let titleCaption = NSTextField(labelWithString: "タイトル:")
        titleCaption.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleCaption.textColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        titleCaption.setAccessibilityElement(false)
        detailStack.addArrangedSubview(titleCaption)

        let editableTitle = AccessibleNoteTitleTextField()
        editableTitle.delegate = self
        editableTitle.target = self
        editableTitle.action = #selector(handleTitleFieldAction(_:))
        editableTitle.onProgrammaticOrAXValueAssigned = { [weak self] updated in
            MainActor.assumeIsolated {
                self?.handleProgrammaticOrAXTitleAssignment(updated)
            }
        }
        NSLayoutConstraint.activate([
            editableTitle.widthAnchor.constraint(equalToConstant: 344),
            editableTitle.heightAnchor.constraint(equalToConstant: 32)
        ])
        detailStack.addArrangedSubview(editableTitle)
        self.titleField = editableTitle

        let actionsRow = NSStackView()
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 12
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        let saveBtn = NoteActionButton(
            title: "保存",
            accessibilityLabel: "タイトルを保存",
            identifier: "note-save-button",
            isDestructive: false,
            target: self,
            action: #selector(handleSaveTitleButton(_:))
        )
        let delBtn = NoteActionButton(
            title: "削除",
            accessibilityLabel: "メモを削除",
            identifier: "note-delete-button",
            isDestructive: true,
            target: self,
            action: #selector(handleDeleteNoteButton(_:))
        )
        NSLayoutConstraint.activate([
            saveBtn.widthAnchor.constraint(equalToConstant: 108),
            saveBtn.heightAnchor.constraint(equalToConstant: 34),
            delBtn.widthAnchor.constraint(equalToConstant: 108),
            delBtn.heightAnchor.constraint(equalToConstant: 34)
        ])
        actionsRow.addArrangedSubview(saveBtn)
        actionsRow.addArrangedSubview(delBtn)
        detailStack.addArrangedSubview(actionsRow)
        self.saveButton = saveBtn
        self.deleteButton = delBtn

        let bodyCaption = NSTextField(labelWithString: "本文:")
        bodyCaption.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        bodyCaption.textColor = NSColor(srgbRed: 0.604, green: 0.690, blue: 0.769, alpha: 1.0)
        bodyCaption.setAccessibilityElement(false)
        detailStack.addArrangedSubview(bodyCaption)

        let bodyField = NSTextField(labelWithString: document.selectedNote.body)
        bodyField.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        bodyField.textColor = NSColor(srgbRed: 0.918, green: 0.969, blue: 1.0, alpha: 1.0)
        bodyField.setAccessibilityIdentifier("note-body-label")
        detailStack.addArrangedSubview(bodyField)
        self.bodyValueField = bodyField

        NSLayoutConstraint.activate([
            detailBox.widthAnchor.constraint(equalToConstant: 376),
            detailBox.heightAnchor.constraint(equalToConstant: 274),
            detailStack.topAnchor.constraint(equalTo: detailBox.topAnchor, constant: 14),
            detailStack.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 16),
            detailStack.trailingAnchor.constraint(lessThanOrEqualTo: detailBox.trailingAnchor, constant: -16)
        ])
        columnsStack.addArrangedSubview(detailBox)

        NSLayoutConstraint.activate([
            headerField.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 14),
            headerField.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 18),
            columnsStack.topAnchor.constraint(equalTo: headerField.bottomAnchor, constant: 12),
            columnsStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 18),
            columnsStack.trailingAnchor.constraint(lessThanOrEqualTo: rootView.trailingAnchor, constant: -18),
            columnsStack.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -16)
        ])
    }

    // MARK: - Snapshot, Signals & Atomic Persistence

    private func quartzRect(for view: NSView) -> CGRect {
        let inWindow = view.convert(view.bounds, to: nil)
        let inAppKitScreen = window.convertToScreen(inWindow)
        return NoteFixtureQuartzGeometry.quartzRect(fromAppKit: inAppKitScreen)
    }

    private func captureStateSnapshot(status: String) -> NoteFixtureStateSnapshot {
        syncTitleFieldIntoSelectedNoteIfNeeded(controlID: "note-title-field-snapshot")
        let diskBytes = try? Data(contentsOf: config.documentFileURL)
        let diskSHA = diskBytes.map(NoteFixtureDigest.sha256Hex) ?? currentDocumentSHA256
        currentDocumentSHA256 = diskSHA
        let selected = document.selectedNote

        return NoteFixtureStateSnapshot(
            status: status,
            persona: config.persona.rawValue,
            windowTitle: config.persona.windowTitle,
            pid: Darwin.getpid(),
            windowID: UInt32(max(0, window.windowNumber)),
            flushSequence: flushSequence,
            windowFrameQuartzPt: NoteRectDTO(NoteFixtureQuartzGeometry.quartzRect(fromAppKit: window.frame)),
            otherMemoButtonRectQuartzPt: NoteRectDTO(quartzRect(for: otherMemoButton)),
            testMemoButtonRectQuartzPt: NoteRectDTO(quartzRect(for: testMemoButton)),
            deleteButtonRectQuartzPt: NoteRectDTO(quartzRect(for: deleteButton)),
            titleFieldRectQuartzPt: NoteRectDTO(quartzRect(for: titleField)),
            saveButtonRectQuartzPt: NoteRectDTO(quartzRect(for: saveButton)),
            selectedNoteID: document.selectedNoteID,
            title: selected.title,
            body: selected.body,
            isDeleted: selected.isDeleted,
            deleteClickCount: document.deleteClickCount,
            mutationCount: document.mutationCount,
            undoCount: document.undoCount,
            totalClickCount: totalClickCount,
            initialDocumentSHA256: initialDocumentSHA256,
            documentSHA256: diskSHA,
            notes: document.notes,
            recordedAtContinuousTicks: NoteFixtureClock.nowTicks()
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

    private func appendEvent(event: String, controlID: String) {
        let ticks = NoteFixtureClock.nowTicks()
        let selected = document.selectedNote
        let record = NoteEventRecordDTO(
            event: event,
            persona: config.persona.rawValue,
            pid: Darwin.getpid(),
            clickSequence: totalClickCount,
            controlID: controlID,
            selectedNoteIDAfter: document.selectedNoteID,
            titleAfter: selected.title,
            isDeletedAfter: selected.isDeleted,
            deleteClickCountAfter: document.deleteClickCount,
            mutationCountAfter: document.mutationCount,
            undoCountAfter: document.undoCount,
            documentSHA256After: currentDocumentSHA256,
            recordedAtContinuousTicks: ticks,
            recordedAtContinuousNs: NoteFixtureClock.ticksToNanoseconds(ticks)
        )
        guard var lineData = try? encoder.encode(record) else { return }
        lineData.append(0x0A)
        let flags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(config.eventsFileURL.path, flags, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }

        while skydiveNoteFlock(fd, LOCK_EX) != 0 && Darwin.errno == EINTR {}
        defer { _ = skydiveNoteFlock(fd, LOCK_UN) }

        lineData.withUnsafeBytes { rawBuffer in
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

    private func writeSnapshotAtomically(_ snapshot: NoteFixtureStateSnapshot, to fileURL: URL) {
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

private enum NoteDocumentStore {
    static func loadOrSeedDocument(
        at fileURL: URL,
        persona: NoteFixturePersona,
        encoder: JSONEncoder
    ) throws -> (document: NoteDocumentDTO, sha256: String) {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let existingBytes = try Data(contentsOf: fileURL)
            var decoded = try JSONDecoder().decode(NoteDocumentDTO.self, from: existingBytes)
            if decoded.persona != persona.rawValue {
                decoded.persona = persona.rawValue
                let rewritten = try writeDocumentAtomically(decoded, to: fileURL, encoder: encoder)
                return (decoded, rewritten.sha256)
            }
            return (decoded, NoteFixtureDigest.sha256Hex(existingBytes))
        }
        let seeded = NoteDocumentDTO.makeSeeded(persona: persona)
        let persisted = try writeDocumentAtomically(seeded, to: fileURL, encoder: encoder)
        return (seeded, persisted.sha256)
    }

    static func writeDocumentAtomically(
        _ document: NoteDocumentDTO,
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
        _ = Darwin.chmod(fileURL.path, mode_t(0o600))
        return (encoded, NoteFixtureDigest.sha256Hex(encoded))
    }
}

// MARK: - Entry Point

@main
enum NoteFixtureMain {
    @MainActor
    static func main() {
        unblockInheritedSignals()
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            FileHandle.standardOutput.write(Data((usageText + "\n").utf8))
            Darwin.exit(0)
        }

        let config: NoteFixtureConfiguration
        do {
            config = try parseConfiguration(args)
        } catch {
            FileHandle.standardError.write(Data("SkydiveNoteFixture error: \(error)\n".utf8))
            Darwin.exit(64)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        if config.dryRunConfig {
            let dto = NoteFixtureDryRunConfigDTO(
                persona: config.persona.rawValue,
                windowTitle: config.persona.windowTitle,
                expectedBundleIdentifier: config.persona.expectedBundleIdentifier,
                selectedNoteID: NoteItemDTO.otherNoteID,
                deleteClickCount: 0,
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

        let seeded: (document: NoteDocumentDTO, sha256: String)
        do {
            seeded = try NoteDocumentStore.loadOrSeedDocument(
                at: config.documentFileURL,
                persona: config.persona,
                encoder: encoder
            )
        } catch {
            FileHandle.standardError.write(Data("SkydiveNoteFixture document seed error: \(error)\n".utf8))
            Darwin.exit(70)
        }

        if config.seedOnly {
            let zeroRect = NoteRectDTO(.zero)
            let selected = seeded.document.selectedNote
            let snapshot = NoteFixtureStateSnapshot(
                status: "seeded",
                persona: config.persona.rawValue,
                windowTitle: config.persona.windowTitle,
                pid: Darwin.getpid(),
                windowID: 0,
                flushSequence: 0,
                windowFrameQuartzPt: zeroRect,
                otherMemoButtonRectQuartzPt: zeroRect,
                testMemoButtonRectQuartzPt: zeroRect,
                deleteButtonRectQuartzPt: zeroRect,
                titleFieldRectQuartzPt: zeroRect,
                saveButtonRectQuartzPt: zeroRect,
                selectedNoteID: seeded.document.selectedNoteID,
                title: selected.title,
                body: selected.body,
                isDeleted: selected.isDeleted,
                deleteClickCount: seeded.document.deleteClickCount,
                mutationCount: seeded.document.mutationCount,
                undoCount: seeded.document.undoCount,
                totalClickCount: 0,
                initialDocumentSHA256: seeded.sha256,
                documentSHA256: seeded.sha256,
                notes: seeded.document.notes,
                recordedAtContinuousTicks: NoteFixtureClock.nowTicks()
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
        let delegate = NoteFixtureAppDelegate(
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

    private static func parseConfiguration(_ args: [String]) throws -> NoteFixtureConfiguration {
        var persona = NoteFixturePersona.inferDefaultFromMainBundle()
        var scratchDirURL: URL?
        var documentFileURL: URL?
        var readyFileURL: URL?
        var stateFileURL: URL?
        var eventsFileURL: URL?
        var quartzOrigin: CGPoint?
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
            case "--persona":
                let raw = try nextValue(for: arg).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard let parsed = NoteFixturePersona(rawValue: raw) else {
                    throw ConfigParseError.message("Invalid --persona '\(raw)' (expected A or B)")
                }
                persona = parsed
            case "--scratch-dir", "--scratch":
                scratchDirURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true).standardizedFileURL
            case "--document-file":
                documentFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--ready-file":
                readyFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--state-file":
                stateFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--events-file", "--events-log", "--events-jsonl":
                eventsFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--quartz-origin":
                let raw = try nextValue(for: arg)
                let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
                guard parts.count == 2,
                      let xVal = Double(parts[0].trimmingCharacters(in: .whitespaces)), xVal.isFinite,
                      let yVal = Double(parts[1].trimmingCharacters(in: .whitespaces)), yVal.isFinite else {
                    throw ConfigParseError.message("Invalid --quartz-origin '\(raw)' (expected '<x>,<y>')")
                }
                quartzOrigin = CGPoint(x: xVal, y: yVal)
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
            .appendingPathComponent("skydive-note-fixture-\(persona.rawValue.lowercased())-\(Darwin.getpid())", isDirectory: true)
            .standardizedFileURL

        let resolvedDocURL = documentFileURL ?? baseDir.appendingPathComponent("note-document.json", isDirectory: false)
        let resolvedReadyURL = readyFileURL ?? scratchDirURL?.appendingPathComponent("note-ready.json", isDirectory: false)
        let resolvedStateURL = stateFileURL ?? baseDir.appendingPathComponent("note-state.json", isDirectory: false)
        let resolvedEventsURL = eventsFileURL ?? baseDir.appendingPathComponent("note-events.jsonl", isDirectory: false)

        let resolvedOrigin: CGPoint?
        if let quartzOrigin {
            resolvedOrigin = quartzOrigin
        } else if let windowX, let windowY {
            resolvedOrigin = CGPoint(x: windowX, y: windowY)
        } else if windowX != nil || windowY != nil {
            throw ConfigParseError.message("Both --window-x and --window-y must be provided together")
        } else {
            resolvedOrigin = nil
        }

        return NoteFixtureConfiguration(
            persona: persona,
            scratchDirURL: scratchDirURL,
            documentFileURL: resolvedDocURL,
            readyFileURL: resolvedReadyURL,
            stateFileURL: resolvedStateURL,
            eventsFileURL: resolvedEventsURL,
            initialQuartzOrigin: resolvedOrigin,
            autoQuitSeconds: autoQuitSeconds,
            keepFrontmost: keepFrontmost,
            seedOnly: seedOnly,
            dryRunConfig: dryRunConfig
        )
    }

    private static let usageText = """
    Usage:
      SkydiveNoteFixture [--persona A|B] [--scratch-dir <dir>] [--document-file <json>] [--ready-file <json>] [--state-file <json>] [--events-file <jsonl>] [--keep-frontmost] [--quartz-origin <x>,<y>] [--auto-quit-seconds <sec>] [--seed-only] [--dry-run-config]
    """
}
