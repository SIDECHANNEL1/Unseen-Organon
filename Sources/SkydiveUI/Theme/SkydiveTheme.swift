import AppKit
import CoreGraphics
import SkydiveCore
import SwiftUI

public enum ResolvedColorScheme: String, Sendable, Equatable, Hashable, CaseIterable {
    case dark
    case light
}

public struct SkydiveColorToken: Sendable, Equatable, Hashable {
    public let hex: String
    public let redByte: UInt8
    public let greenByte: UInt8
    public let blueByte: UInt8
    public let alpha: CGFloat

    public init(redByte: UInt8, greenByte: UInt8, blueByte: UInt8, alpha: CGFloat = 1.0) {
        let clampedAlpha = min(max(alpha, 0.0), 1.0)
        self.redByte = redByte
        self.greenByte = greenByte
        self.blueByte = blueByte
        self.alpha = clampedAlpha
        self.hex = String(format: "#%02x%02x%02x", redByte, greenByte, blueByte)
    }

    public var isOpaque: Bool {
        alpha == 1.0
    }

    public var red: Double {
        Double(redByte) / 255.0
    }

    public var green: Double {
        Double(greenByte) / 255.0
    }

    public var blue: Double {
        Double(blueByte) / 255.0
    }

    public var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: Double(alpha))
    }

    public var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(red),
            green: CGFloat(green),
            blue: CGFloat(blue),
            alpha: alpha
        )
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(red),
            green: CGFloat(green),
            blue: CGFloat(blue),
            alpha: alpha
        )
    }

    public var relativeLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            if channel <= 0.04045 {
                return channel / 12.92
            }
            return pow((channel + 0.055) / 1.055, 2.4)
        }
        let r = linearize(red)
        let g = linearize(green)
        let b = linearize(blue)
        return (0.2126 * r) + (0.7152 * g) + (0.0722 * b)
    }

    public func contrastRatio(against other: SkydiveColorToken) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

public struct SkydiveTheme: Sendable, Equatable, Hashable {
    /// Opaque surface policy invariant across all HUD and window chrome.
    public static let usesTranslucency: Bool = false

    /// Explicit 2 pt keyboard focus ring width.
    public static let focusRingWidthPt: CGFloat = 2.0

    /// Discrete calm transition ceiling (120 ms), snapping to 0 ms under Reduce Motion.
    public static let standardTransitionDurationMs: Int = 120

    public let scheme: ResolvedColorScheme
    public let surfacePrimary: SkydiveColorToken
    public let surfaceElevated: SkydiveColorToken
    public let border: SkydiveColorToken
    public let inkPrimary: SkydiveColorToken
    public let inkSecondary: SkydiveColorToken
    public let accentCyan: SkydiveColorToken
    public let accentAmber: SkydiveColorToken
    public let accentPink: SkydiveColorToken

    public init(
        scheme: ResolvedColorScheme,
        surfacePrimary: SkydiveColorToken,
        surfaceElevated: SkydiveColorToken,
        border: SkydiveColorToken,
        inkPrimary: SkydiveColorToken,
        inkSecondary: SkydiveColorToken,
        accentCyan: SkydiveColorToken,
        accentAmber: SkydiveColorToken,
        accentPink: SkydiveColorToken
    ) {
        self.scheme = scheme
        self.surfacePrimary = surfacePrimary
        self.surfaceElevated = surfaceElevated
        self.border = border
        self.inkPrimary = inkPrimary
        self.inkSecondary = inkSecondary
        self.accentCyan = accentCyan
        self.accentAmber = accentAmber
        self.accentPink = accentPink
    }

    /// Capri In You Dark opaque HUD palette.
    public static let dark = SkydiveTheme(
        scheme: .dark,
        surfacePrimary: SkydiveColorToken(redByte: 0x0D, greenByte: 0x13, blueByte: 0x1A),
        surfaceElevated: SkydiveColorToken(redByte: 0x15, greenByte: 0x1F, blueByte: 0x2B),
        border: SkydiveColorToken(redByte: 0x24, greenByte: 0x34, blueByte: 0x47),
        inkPrimary: SkydiveColorToken(redByte: 0xEA, greenByte: 0xF7, blueByte: 0xFF),
        inkSecondary: SkydiveColorToken(redByte: 0x9A, greenByte: 0xB0, blueByte: 0xC4),
        accentCyan: SkydiveColorToken(redByte: 0x38, greenByte: 0xD9, blueByte: 0xF5),
        accentAmber: SkydiveColorToken(redByte: 0xF5, greenByte: 0xB9, blueByte: 0x42),
        accentPink: SkydiveColorToken(redByte: 0xFF, greenByte: 0x5C, blueByte: 0x8A)
    )

    /// Capri In You Light opaque HUD palette with AA-compliant contrast on both primary and elevated surfaces.
    public static let light = SkydiveTheme(
        scheme: .light,
        surfacePrimary: SkydiveColorToken(redByte: 0xF4, greenByte: 0xF8, blueByte: 0xFC),
        surfaceElevated: SkydiveColorToken(redByte: 0xE7, greenByte: 0xEF, blueByte: 0xF6),
        border: SkydiveColorToken(redByte: 0xB8, greenByte: 0xCA, blueByte: 0xDB),
        inkPrimary: SkydiveColorToken(redByte: 0x0D, greenByte: 0x18, blueByte: 0x24),
        inkSecondary: SkydiveColorToken(redByte: 0x3E, greenByte: 0x54, blueByte: 0x69),
        accentCyan: SkydiveColorToken(redByte: 0x00, greenByte: 0x71, blueByte: 0x8A),
        accentAmber: SkydiveColorToken(redByte: 0x94, greenByte: 0x58, blueByte: 0x00),
        accentPink: SkydiveColorToken(redByte: 0xC4, greenByte: 0x18, blueByte: 0x4E)
    )

    public var focusRing: SkydiveColorToken {
        accentCyan
    }

    public var allTokens: [SkydiveColorToken] {
        [
            surfacePrimary,
            surfaceElevated,
            border,
            inkPrimary,
            inkSecondary,
            accentCyan,
            accentAmber,
            accentPink
        ]
    }

    public static func palette(for scheme: ResolvedColorScheme) -> SkydiveTheme {
        switch scheme {
        case .dark:
            return .dark
        case .light:
            return .light
        }
    }

    public static func resolve(
        appearanceMode: AppearanceMode,
        systemColorScheme: ColorScheme? = nil
    ) -> SkydiveTheme {
        switch appearanceMode {
        case .dark:
            return .dark
        case .light:
            return .light
        case .system:
            if let systemColorScheme {
                return (systemColorScheme == .light) ? .light : .dark
            }
            return .dark
        }
    }

    @MainActor
    public static func resolveForAppAppearance(
        appearanceMode: AppearanceMode,
        effectiveAppearance: NSAppearance? = NSApp?.effectiveAppearance
    ) -> SkydiveTheme {
        switch appearanceMode {
        case .dark:
            return .dark
        case .light:
            return .light
        case .system:
            if let match = effectiveAppearance?.bestMatch(from: [.darkAqua, .aqua]) {
                return (match == .aqua) ? .light : .dark
            }
            return .dark
        }
    }

    public func accentToken(for state: SessionState) -> SkydiveColorToken {
        switch state {
        case .listening, .thinking:
            return accentCyan
        case .acting, .awaitingApproval:
            return accentPink
        case .paused:
            return accentAmber
        case .idle, .muted, .stopped:
            return inkSecondary
        }
    }

    public static func transitionDurationMs(reduceMotion: Bool) -> Int {
        reduceMotion ? 0 : standardTransitionDurationMs
    }

    public static func transitionDurationSeconds(reduceMotion: Bool) -> TimeInterval {
        Double(transitionDurationMs(reduceMotion: reduceMotion)) / 1_000.0
    }

    public static func transitionAnimation(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else {
            return nil
        }
        return .easeOut(duration: transitionDurationSeconds(reduceMotion: false))
    }

    @MainActor
    public static var isSystemReduceMotionEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    @MainActor
    public static var currentTransitionDurationMs: Int {
        transitionDurationMs(reduceMotion: isSystemReduceMotionEnabled)
    }
}

private struct SkydiveThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue: SkydiveTheme = .dark
}

public extension EnvironmentValues {
    var skydiveTheme: SkydiveTheme {
        get { self[SkydiveThemeEnvironmentKey.self] }
        set { self[SkydiveThemeEnvironmentKey.self] = newValue }
    }
}

public enum SkydiveButtonTone: Sendable, Equatable {
    case neutral
    case activeCyan
    case amber
    case pinkStop
}

public struct SkydiveHUDButtonStyle: ButtonStyle {
    public let theme: SkydiveTheme
    public let tone: SkydiveButtonTone
    public let isEnabled: Bool
    public let isFocused: Bool
    public let reduceMotionOverride: Bool?
    public let cornerRadius: CGFloat
    public let horizontalPadding: CGFloat
    public let verticalPadding: CGFloat

    public init(
        theme: SkydiveTheme,
        tone: SkydiveButtonTone = .neutral,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        reduceMotionOverride: Bool? = nil,
        cornerRadius: CGFloat = 6,
        horizontalPadding: CGFloat = 8,
        verticalPadding: CGFloat = 4
    ) {
        self.theme = theme
        self.tone = tone
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.reduceMotionOverride = reduceMotionOverride
        self.cornerRadius = cornerRadius
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
    }

    public func makeBody(configuration: Configuration) -> some View {
        SkydiveHUDButtonBody(
            configuration: configuration,
            theme: theme,
            tone: tone,
            isEnabled: isEnabled,
            isFocused: isFocused,
            reduceMotionOverride: reduceMotionOverride,
            cornerRadius: cornerRadius,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding
        )
    }
}

private struct SkydiveHUDButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let theme: SkydiveTheme
    let tone: SkydiveButtonTone
    let isEnabled: Bool
    let isFocused: Bool
    let reduceMotionOverride: Bool?
    let cornerRadius: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat

    private var reduceMotion: Bool {
        reduceMotionOverride ?? SkydiveTheme.isSystemReduceMotionEnabled
    }

    private var borderToken: SkydiveColorToken {
        switch tone {
        case .neutral:
            return theme.border
        case .activeCyan:
            return theme.accentCyan
        case .amber:
            return theme.accentAmber
        case .pinkStop:
            return theme.accentPink
        }
    }

    private var foregroundToken: SkydiveColorToken {
        switch tone {
        case .neutral:
            return isEnabled ? theme.inkPrimary : theme.inkSecondary
        case .activeCyan:
            return theme.accentCyan
        case .amber:
            return theme.accentAmber
        case .pinkStop:
            return theme.accentPink
        }
    }

    private var backgroundToken: SkydiveColorToken {
        configuration.isPressed ? theme.surfacePrimary : theme.surfaceElevated
    }

    private var borderWidth: CGFloat {
        (tone == .pinkStop || tone == .activeCyan) ? 1.5 : 1.0
    }

    var body: some View {
        configuration.label
            .foregroundStyle(foregroundToken.color)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(backgroundToken.color)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderToken.color, lineWidth: borderWidth)
            )
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: cornerRadius + 2, style: .continuous)
                        .strokeBorder(
                            theme.focusRing.color,
                            lineWidth: SkydiveTheme.focusRingWidthPt
                        )
                        .padding(-2)
                }
            }
            .tint(theme.focusRing.color)
            .animation(SkydiveTheme.transitionAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
