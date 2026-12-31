import Foundation

public enum InputModality: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case voice
    case text

    public var toggled: InputModality {
        switch self {
        case .voice:
            return .text
        case .text:
            return .voice
        }
    }

    public var displayName: String {
        switch self {
        case .voice:
            return "Voice Mode"
        case .text:
            return "Text Mode"
        }
    }
}

public enum ActionSpeedProfile: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case deliberate
    case balanced
    case fast

    public var displayName: String {
        switch self {
        case .deliberate:
            return "Deliberate"
        case .balanced:
            return "Balanced"
        case .fast:
            return "Fast"
        }
    }

    public var easeDurationMs: Int {
        switch self {
        case .deliberate:
            return 220
        case .balanced:
            return 90
        case .fast:
            return 0
        }
    }

    public var dwellDurationMs: Int {
        switch self {
        case .deliberate:
            return 120
        case .balanced:
            return 40
        case .fast:
            return 12
        }
    }

    public var settleDurationMs: Int {
        switch self {
        case .deliberate:
            return 250
        case .balanced:
            return 80
        case .fast:
            return 40
        }
    }

    public var clickOffsetMs: Int {
        easeDurationMs + dwellDurationMs
    }

    public var totalStepDurationMs: Int {
        easeDurationMs + dwellDurationMs + settleDurationMs
    }

    public var easeDurationNs: UInt64 {
        UInt64(easeDurationMs) * 1_000_000
    }

    public var dwellDurationNs: UInt64 {
        UInt64(dwellDurationMs) * 1_000_000
    }

    public var settleDurationNs: UInt64 {
        UInt64(settleDurationMs) * 1_000_000
    }

    public var clickOffsetNs: UInt64 {
        UInt64(clickOffsetMs) * 1_000_000
    }

    public var totalStepDurationNs: UInt64 {
        UInt64(totalStepDurationMs) * 1_000_000
    }
}

public struct ComposerTypingState: Sendable, Equatable, Hashable, Codable {
    public var isFocused: Bool
    public var hasMarkedText: Bool
    public var hasActiveTyping: Bool

    public init(
        isFocused: Bool = false,
        hasMarkedText: Bool = false,
        hasActiveTyping: Bool = false
    ) {
        self.isFocused = isFocused
        self.hasMarkedText = hasMarkedText
        self.hasActiveTyping = hasActiveTyping
    }

    public static let inactive = ComposerTypingState()

    public var holdsMotor: Bool {
        isFocused || hasMarkedText || hasActiveTyping
    }
}

public enum AppearanceMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case system
    case dark
    case light

    public var displayName: String {
        switch self {
        case .system:
            return "System"
        case .dark:
            return "Dark"
        case .light:
            return "Light"
        }
    }
}

public enum HUDSnapCorner: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case topCenter
    case topLeft
    case topRight

    public var displayName: String {
        switch self {
        case .topCenter:
            return "Top Centre"
        case .topLeft:
            return "Top Left"
        case .topRight:
            return "Top Right"
        }
    }
}

public enum SettingsTabID: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case permissionsAndReadiness
    case modelsAndAccounts
    case interactionAndSpeed
    case customInstructions
    case appearanceAndPrivacy

    public var title: String {
        switch self {
        case .permissionsAndReadiness:
            return "Permissions & Readiness"
        case .modelsAndAccounts:
            return "Models & Accounts"
        case .interactionAndSpeed:
            return "Interaction & Speed"
        case .customInstructions:
            return "Custom Instructions"
        case .appearanceAndPrivacy:
            return "Appearance & Privacy"
        }
    }
}

public enum SettingsNavigationTarget: Sendable, Equatable, Hashable, Codable {
    case permission(PermissionKind)
    case appleIntelligence
}

public struct KeyboardShortcutSpec: Sendable, Equatable, Hashable, Codable {
    public var keyCode: UInt16
    public var carbonModifiers: UInt32
    public var displayLabel: String

    public init(
        keyCode: UInt16,
        carbonModifiers: UInt32,
        displayLabel: String
    ) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.displayLabel = displayLabel
    }

    /// Default summon shortcut: Control+Space (`kVK_Space = 0x31 = 49`, `controlKey = 1 << 12 = 4096`).
    public static let defaultControlSpace = KeyboardShortcutSpec(
        keyCode: 49,
        carbonModifiers: 4096,
        displayLabel: "\u{2303}Space"
    )
}
