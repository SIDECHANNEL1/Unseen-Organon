import AppKit
import SkydiveCore
import SwiftUI

@MainActor
public final class IMETextComposerTextView: NSTextView {
    private static let returnKeyCode: UInt16 = 36
    private static let keypadEnterKeyCode: UInt16 = 76

    public var placeholderString: String = "Ask or instruct Skydive…" {
        didSet {
            needsDisplay = true
        }
    }

    public var theme: SkydiveTheme = .dark {
        didSet {
            applyTheme()
        }
    }

    public var onTextChange: ((String) -> Void)?
    public var onSubmit: ((String) -> Void)?
    public var onTypingStateChange: ((ComposerTypingState) -> Void)?
    public var onFocusMotorHoldChange: ((_ isFocused: Bool, _ hasActiveTyping: Bool) -> Void)?
    public var onFocusChanged: ((Bool) -> Void)?

    public private(set) var isComposerFocused: Bool = false
    private var hasEditedSinceFocusOrSubmit: Bool = false
    private var isHandlingMarkedTextKeyDown: Bool = false
    private var isSuppressingMotorHoldReleaseForSubmit: Bool = false
    private let ownedTextStorage: NSTextStorage?

    override public convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, textContainer: nil)
    }

    override public init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        let resolvedContainer: NSTextContainer
        if let container {
            self.ownedTextStorage = container.layoutManager?.textStorage
            resolvedContainer = container
        } else {
            let textStorage = NSTextStorage()
            let layoutManager = NSLayoutManager()
            textStorage.addLayoutManager(layoutManager)
            let createdContainer = NSTextContainer(
                containerSize: NSSize(
                    width: max(frameRect.width, 160),
                    height: CGFloat.greatestFiniteMagnitude
                )
            )
            createdContainer.widthTracksTextView = true
            layoutManager.addTextContainer(createdContainer)
            self.ownedTextStorage = textStorage
            resolvedContainer = createdContainer
        }

        super.init(frame: frameRect, textContainer: resolvedContainer)
        configureTextView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override public var needsPanelToBecomeKey: Bool {
        true
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public var acceptsFirstResponder: Bool {
        isEditable && isSelectable
    }

    public var currentTypingState: ComposerTypingState {
        let marked = hasMarkedText()
        let activeTyping = marked || (hasEditedSinceFocusOrSubmit && !string.isEmpty)
        return ComposerTypingState(
            isFocused: isComposerFocused,
            hasMarkedText: marked,
            hasActiveTyping: activeTyping
        )
    }

    public func setComposerTextProgrammatically(_ newValue: String) {
        guard string != newValue, !hasMarkedText() else {
            return
        }
        string = newValue
        if newValue.isEmpty {
            hasEditedSinceFocusOrSubmit = false
        }
        needsDisplay = true
        publishTypingState()
    }

    override public func mouseDown(with event: NSEvent) {
        if let panel = window as? NSPanel, !panel.isKeyWindow {
            panel.makeKey()
        }
        if let hostWindow = window, hostWindow.firstResponder !== self {
            _ = hostWindow.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
    }

    override public func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            isComposerFocused = true
            needsDisplay = true
            publishTypingState()
        }
        return accepted
    }

    override public func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            isComposerFocused = false
            hasEditedSinceFocusOrSubmit = false
            needsDisplay = true
            publishTypingState()
        }
        return resigned
    }

    override public func setMarkedText(
        _ string: Any,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        if hasMarkedText() {
            hasEditedSinceFocusOrSubmit = true
        }
        needsDisplay = true
        publishTypingState()
    }

    override public func unmarkText() {
        super.unmarkText()
        needsDisplay = true
        publishTypingState()
    }

    override public func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        hasEditedSinceFocusOrSubmit = !self.string.isEmpty
        needsDisplay = true
        onTextChange?(self.string)
        publishTypingState()
    }

    override public func didChangeText() {
        super.didChangeText()
        hasEditedSinceFocusOrSubmit = hasMarkedText() || !string.isEmpty
        needsDisplay = true
        onTextChange?(string)
        publishTypingState()
    }

    override public func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isReturnOrEnter = (event.keyCode == Self.returnKeyCode || event.keyCode == Self.keypadEnterKeyCode)

        if isReturnOrEnter {
            if hasMarkedText() {
                isHandlingMarkedTextKeyDown = true
                defer {
                    isHandlingMarkedTextKeyDown = false
                    publishTypingState()
                }
                super.keyDown(with: event)
                return
            }

            let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
            if flags.contains(.shift) && flags.isDisjoint(with: disallowedModifiers) {
                insertLiteralNewline()
                return
            }

            if flags.isDisjoint(with: [.shift, .command, .control, .option]) {
                submitCurrentTextIfNonEmpty()
                return
            }
        }

        super.keyDown(with: event)
    }

    override public func insertNewline(_ sender: Any?) {
        if hasMarkedText() || isHandlingMarkedTextKeyDown {
            return
        }

        if let currentFlags = NSApp?.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask),
           currentFlags.contains(.shift),
           currentFlags.isDisjoint(with: [.command, .control, .option]) {
            insertLiteralNewline()
            return
        }

        submitCurrentTextIfNonEmpty()
    }

    override public func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        if hasMarkedText() || isHandlingMarkedTextKeyDown {
            return
        }
        insertLiteralNewline()
    }

    override public func insertLineBreak(_ sender: Any?) {
        if hasMarkedText() || isHandlingMarkedTextKeyDown {
            return
        }
        insertLiteralNewline()
    }

    override public func insertTab(_ sender: Any?) {
        guard !hasMarkedText(), !isHandlingMarkedTextKeyDown else {
            return
        }
        window?.selectNextKeyView(self)
    }

    override public func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText(), !isHandlingMarkedTextKeyDown else {
            return
        }
        window?.selectPreviousKeyView(self)
    }

    override public func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText(), !isHandlingMarkedTextKeyDown else {
            return
        }
        releaseComposerFocus()
    }

    override public func doCommand(by selector: Selector) {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            insertNewline(nil)
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
             #selector(NSResponder.insertLineBreak(_:)):
            insertNewlineIgnoringFieldEditor(nil)
        case #selector(NSResponder.insertTab(_:)):
            insertTab(nil)
        case #selector(NSResponder.insertBacktab(_:)):
            insertBacktab(nil)
        case #selector(NSResponder.cancelOperation(_:)):
            cancelOperation(nil)
        default:
            super.doCommand(by: selector)
        }
    }

    override public func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        guard string.isEmpty, !hasMarkedText(), !placeholderString.isEmpty else {
            return
        }

        let inset = textContainerInset
        let padding = textContainer?.lineFragmentPadding ?? 4
        let drawOrigin = NSPoint(x: inset.width + padding, y: inset.height)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? FontLoader.bodyNSFont(size: 13, weight: .regular),
            .foregroundColor: theme.inkSecondary.nsColor
        ]
        (placeholderString as NSString).draw(at: drawOrigin, withAttributes: attributes)
    }

    private func configureTextView() {
        isEditable = true
        isSelectable = true
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainerInset = NSSize(width: 6, height: 6)
        textContainer?.lineFragmentPadding = 4
        textContainer?.widthTracksTextView = true

        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false

        font = FontLoader.bodyNSFont(size: 13, weight: .regular)
        applyTheme()
    }

    private func applyTheme() {
        drawsBackground = true
        backgroundColor = theme.surfaceElevated.nsColor
        textColor = theme.inkPrimary.nsColor
        insertionPointColor = theme.accentCyan.nsColor
        selectedTextAttributes = [
            .backgroundColor: theme.border.nsColor,
            .foregroundColor: theme.inkPrimary.nsColor
        ]
        typingAttributes = [
            .font: FontLoader.bodyNSFont(size: 13, weight: .regular),
            .foregroundColor: theme.inkPrimary.nsColor
        ]
        needsDisplay = true
    }

    private func insertLiteralNewline() {
        let currentLength = (string as NSString).length
        let rawRange = selectedRange()
        let clampedLocation = min(max(rawRange.location, 0), currentLength)
        let clampedLength = min(max(rawRange.length, 0), currentLength - clampedLocation)
        let insertionRange = NSRange(location: clampedLocation, length: clampedLength)
        insertText("\n", replacementRange: insertionRange)
    }

    private func submitCurrentTextIfNonEmpty() {
        guard !hasMarkedText() else {
            return
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }

        string = ""
        hasEditedSinceFocusOrSubmit = false
        needsDisplay = true
        onTextChange?("")
        do {
            isSuppressingMotorHoldReleaseForSubmit = (onSubmit != nil)
            defer { isSuppressingMotorHoldReleaseForSubmit = false }
            releaseComposerFocus()
        }
        onSubmit?(trimmed)
    }

    private func releaseComposerFocus() {
        if let hostWindow = window, hostWindow.firstResponder === self {
            if !hostWindow.makeFirstResponder(nil) || isComposerFocused || hasEditedSinceFocusOrSubmit {
                isComposerFocused = false
                hasEditedSinceFocusOrSubmit = false
                needsDisplay = true
                publishTypingState()
            }
        } else if isComposerFocused || hasEditedSinceFocusOrSubmit {
            isComposerFocused = false
            hasEditedSinceFocusOrSubmit = false
            needsDisplay = true
            publishTypingState()
        } else {
            publishTypingState()
        }
    }

    private func publishTypingState() {
        let state = currentTypingState
        onTypingStateChange?(state)
        if !isSuppressingMotorHoldReleaseForSubmit {
            onFocusMotorHoldChange?(state.isFocused, state.hasActiveTyping)
        }
        onFocusChanged?(state.isFocused)
        onFocusChangeForContainer?(state.isFocused)
    }

    fileprivate var onFocusChangeForContainer: ((Bool) -> Void)?
}

@MainActor
public final class IMETextComposerContainerView: NSView {
    public let scrollView: NSScrollView
    public let textView: IMETextComposerTextView

    public var theme: SkydiveTheme {
        didSet {
            textView.theme = theme
            updateBorderAppearance()
        }
    }

    public init(frame frameRect: NSRect = NSRect(x: 0, y: 0, width: 360, height: 36), theme: SkydiveTheme = .dark) {
        self.theme = theme
        self.scrollView = NSScrollView(frame: frameRect)
        self.textView = IMETextComposerTextView(frame: NSRect(origin: .zero, size: frameRect.size))
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true

        scrollView.drawsBackground = true
        scrollView.backgroundColor = theme.surfaceElevated.nsColor
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.theme = theme
        textView.minSize = NSSize(width: 0, height: 30)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scrollView.documentView = textView

        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])

        textView.onFocusChangeForContainer = { [weak self] _ in
            self?.updateBorderAppearance()
        }
        updateBorderAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override public var needsPanelToBecomeKey: Bool {
        true
    }

    private func updateBorderAppearance() {
        scrollView.backgroundColor = theme.surfaceElevated.nsColor
        layer?.backgroundColor = theme.surfaceElevated.cgColor
        if textView.isComposerFocused {
            layer?.borderColor = theme.focusRing.cgColor
            layer?.borderWidth = SkydiveTheme.focusRingWidthPt
        } else {
            layer?.borderColor = theme.border.cgColor
            layer?.borderWidth = 1.0
        }
    }
}

@MainActor
public struct IMETextComposerView: NSViewRepresentable {
    @Binding public var text: String
    public let placeholder: String
    public let theme: SkydiveTheme
    public let isEnabled: Bool
    public let onSubmit: (String) -> Void
    public let onFocusAndTypingHoldChange: (_ isFocused: Bool, _ hasActiveTyping: Bool) -> Void
    public let onFocusChange: ((Bool) -> Void)?
    public let onTypingStateChange: ((ComposerTypingState) -> Void)?

    public init(
        text: Binding<String>,
        placeholder: String = "Ask or instruct Skydive…",
        theme: SkydiveTheme = .dark,
        isEnabled: Bool = true,
        onSubmit: @escaping (String) -> Void,
        onFocusAndTypingHoldChange: @escaping (_ isFocused: Bool, _ hasActiveTyping: Bool) -> Void,
        onFocusChange: ((Bool) -> Void)? = nil,
        onTypingStateChange: ((ComposerTypingState) -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.theme = theme
        self.isEnabled = isEnabled
        self.onSubmit = onSubmit
        self.onFocusAndTypingHoldChange = onFocusAndTypingHoldChange
        self.onFocusChange = onFocusChange
        self.onTypingStateChange = onTypingStateChange
    }

    public func makeNSView(context: Context) -> IMETextComposerContainerView {
        let container = IMETextComposerContainerView(theme: theme)
        configureCallbacks(on: container)
        container.textView.placeholderString = placeholder
        container.textView.isEditable = isEnabled
        container.textView.isSelectable = isEnabled
        container.textView.setComposerTextProgrammatically(text)
        return container
    }

    public func updateNSView(_ nsView: IMETextComposerContainerView, context: Context) {
        configureCallbacks(on: nsView)
        if nsView.theme != theme {
            nsView.theme = theme
        }
        if nsView.textView.placeholderString != placeholder {
            nsView.textView.placeholderString = placeholder
        }
        nsView.textView.isEditable = isEnabled
        nsView.textView.isSelectable = isEnabled
        if nsView.textView.string != text && !nsView.textView.hasMarkedText() {
            nsView.textView.setComposerTextProgrammatically(text)
        }
    }

    private func configureCallbacks(on container: IMETextComposerContainerView) {
        let textBinding = $text
        let submitHandler = onSubmit
        let focusHandler = onFocusAndTypingHoldChange
        let focusOnlyHandler = onFocusChange
        let typingHandler = onTypingStateChange

        container.textView.onTextChange = { updatedText in
            if textBinding.wrappedValue != updatedText {
                textBinding.wrappedValue = updatedText
            }
        }
        container.textView.onSubmit = { submitted in
            if !textBinding.wrappedValue.isEmpty {
                textBinding.wrappedValue = ""
            }
            submitHandler(submitted)
        }
        container.textView.onFocusMotorHoldChange = { isFocused, hasActiveTyping in
            focusHandler(isFocused, hasActiveTyping)
        }
        container.textView.onFocusChanged = focusOnlyHandler
        container.textView.onTypingStateChange = typingHandler
    }
}
