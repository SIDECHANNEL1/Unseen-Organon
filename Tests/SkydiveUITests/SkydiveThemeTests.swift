import AppKit
import CoreGraphics
import CoreText
import SkydiveCore
import SkydiveUI
import SwiftUI
import XCTest

final class SkydiveThemeTests: XCTestCase {
    @MainActor
    func testDarkPaletteExactCapriInYouHexAndOpacityTokens() {
        let dark = SkydiveTheme.dark

        XCTAssertEqual(dark.scheme, .dark)
        XCTAssertEqual(dark.surfacePrimary.hex, "#0d131a")
        XCTAssertEqual(dark.surfaceElevated.hex, "#151f2b")
        XCTAssertEqual(dark.border.hex, "#243447")
        XCTAssertEqual(dark.inkPrimary.hex, "#eaf7ff")
        XCTAssertEqual(dark.inkSecondary.hex, "#9ab0c4")
        XCTAssertEqual(dark.accentCyan.hex, "#38d9f5")
        XCTAssertEqual(dark.accentAmber.hex, "#f5b942")
        XCTAssertEqual(dark.accentPink.hex, "#ff5c8a")
        XCTAssertEqual(dark.focusRing.hex, "#38d9f5")

        XCTAssertFalse(SkydiveTheme.usesTranslucency)
        XCTAssertEqual(dark.allTokens.count, 8)
        for token in dark.allTokens {
            XCTAssertTrue(token.isOpaque, "Token \(token.hex) must be 100% opaque")
            XCTAssertEqual(token.alpha, 1.0, accuracy: 0.0001)
            XCTAssertEqual(token.nsColor.alphaComponent, 1.0, accuracy: 0.0001)
            XCTAssertEqual(token.cgColor.alpha, 1.0, accuracy: 0.0001)
        }
    }

    @MainActor
    func testLightPaletteOpacityContrastAndAppearanceResolution() {
        let light = SkydiveTheme.light
        XCTAssertEqual(light.scheme, .light)
        XCTAssertEqual(light.allTokens.count, 8)

        for token in light.allTokens {
            XCTAssertTrue(token.isOpaque, "Light token \(token.hex) must be 100% opaque")
            XCTAssertEqual(token.alpha, 1.0, accuracy: 0.0001)
            XCTAssertEqual(token.nsColor.alphaComponent, 1.0, accuracy: 0.0001)
        }

        // Verify WCAG AA (>= 4.5:1) legibility for primary/secondary ink and accents across Dark and Light surfaces.
        for palette in [SkydiveTheme.dark, SkydiveTheme.light] {
            for surface in [palette.surfacePrimary, palette.surfaceElevated] {
                XCTAssertGreaterThanOrEqual(
                    palette.inkPrimary.contrastRatio(against: surface),
                    10.0,
                    "\(palette.scheme) primary ink contrast too low against \(surface.hex)"
                )
                XCTAssertGreaterThanOrEqual(
                    palette.inkSecondary.contrastRatio(against: surface),
                    4.5,
                    "\(palette.scheme) secondary ink contrast too low against \(surface.hex)"
                )
                XCTAssertGreaterThanOrEqual(
                    palette.accentCyan.contrastRatio(against: surface),
                    4.5,
                    "\(palette.scheme) cyan accent contrast too low against \(surface.hex)"
                )
                XCTAssertGreaterThanOrEqual(
                    palette.accentAmber.contrastRatio(against: surface),
                    4.5,
                    "\(palette.scheme) amber accent contrast too low against \(surface.hex)"
                )
                XCTAssertGreaterThanOrEqual(
                    palette.accentPink.contrastRatio(against: surface),
                    4.5,
                    "\(palette.scheme) pink accent contrast too low against \(surface.hex)"
                )
            }
        }

        XCTAssertEqual(SkydiveTheme.resolve(appearanceMode: .dark, systemColorScheme: .light), .dark)
        XCTAssertEqual(SkydiveTheme.resolve(appearanceMode: .light, systemColorScheme: .dark), .light)
        XCTAssertEqual(SkydiveTheme.resolve(appearanceMode: .system, systemColorScheme: .dark), .dark)
        XCTAssertEqual(SkydiveTheme.resolve(appearanceMode: .system, systemColorScheme: .light), .light)

        let aquaAppearance = NSAppearance(named: .aqua)
        let darkAquaAppearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(
            SkydiveTheme.resolveForAppAppearance(appearanceMode: .system, effectiveAppearance: aquaAppearance),
            .light
        )
        XCTAssertEqual(
            SkydiveTheme.resolveForAppAppearance(appearanceMode: .system, effectiveAppearance: darkAquaAppearance),
            .dark
        )
    }

    @MainActor
    func testReduceMotionSnapsTransitionsToZeroMillisecondsAndFocusRingWidthIsTwoPoints() {
        XCTAssertEqual(SkydiveTheme.focusRingWidthPt, 2.0, accuracy: 0.0001)
        XCTAssertEqual(SkydiveTheme.standardTransitionDurationMs, 120)
        XCTAssertLessThanOrEqual(SkydiveTheme.standardTransitionDurationMs, 120)

        XCTAssertEqual(SkydiveTheme.transitionDurationMs(reduceMotion: false), 120)
        XCTAssertEqual(SkydiveTheme.transitionDurationMs(reduceMotion: true), 0)

        XCTAssertEqual(SkydiveTheme.transitionDurationSeconds(reduceMotion: false), 0.12, accuracy: 0.0001)
        XCTAssertEqual(SkydiveTheme.transitionDurationSeconds(reduceMotion: true), 0.0, accuracy: 0.0001)

        XCTAssertNotNil(SkydiveTheme.transitionAnimation(reduceMotion: false))
        XCTAssertNil(SkydiveTheme.transitionAnimation(reduceMotion: true))

        let buttonStyle = SkydiveHUDButtonStyle(
            theme: .dark,
            tone: .pinkStop,
            isEnabled: false,
            isFocused: true,
            reduceMotionOverride: true
        )
        XCTAssertEqual(buttonStyle.tone, .pinkStop)
        XCTAssertFalse(buttonStyle.isEnabled)
        XCTAssertTrue(buttonStyle.isFocused)
        XCTAssertEqual(buttonStyle.reduceMotionOverride, true)
    }

    @MainActor
    func testSessionStateAccentMappingMatchesDesignRoles() {
        let dark = SkydiveTheme.dark
        XCTAssertEqual(dark.accentToken(for: .listening), dark.accentCyan)
        XCTAssertEqual(dark.accentToken(for: .thinking), dark.accentCyan)
        XCTAssertEqual(dark.accentToken(for: .acting), dark.accentPink)
        XCTAssertEqual(dark.accentToken(for: .awaitingApproval), dark.accentPink)
        XCTAssertEqual(dark.accentToken(for: .paused(.manualTakeover)), dark.accentAmber)
        XCTAssertEqual(dark.accentToken(for: .paused(.modelUnavailable(.modelNotReady))), dark.accentAmber)
        XCTAssertEqual(dark.accentToken(for: .idle), dark.inkSecondary)
        XCTAssertEqual(dark.accentToken(for: .muted), dark.inkSecondary)
        XCTAssertEqual(dark.accentToken(for: .stopped), dark.inkSecondary)
    }

    @MainActor
    func testFontLoaderRegistersBundledFontsAndPreservesFullwidthJapanesePunctuation() {
        let firstReport = FontLoader.registerBundledFonts()
        let secondReport = FontLoader.registerBundledFonts()
        XCTAssertEqual(firstReport, secondReport)
        XCTAssertEqual(firstReport.resolvedURLs.count, BundledFontAsset.allCases.count)
        XCTAssertTrue(firstReport.allBundledFontsRegistered)

        for weight in SkydiveFontWeight.allCases {
            let font = FontLoader.bodyNSFont(size: 14, weight: weight)
            XCTAssertTrue(
                font.fontName.localizedCaseInsensitiveContains("IBMPlexSansJP"),
                "Expected bundled IBM Plex Sans JP for \(weight), got \(font.fontName)"
            )
            XCTAssertNil(
                font.fontDescriptor.fontAttributes[.featureSettings],
                "Body font \(font.fontName) must not inject OpenType proportional punctuation feature overrides"
            )
        }

        let monoFont = FontLoader.monoNSFont(size: 12)
        XCTAssertTrue(
            monoFont.fontName.localizedCaseInsensitiveContains("ShareTechMono"),
            "Expected bundled ShareTechMono-Regular, got \(monoFont.fontName)"
        )
        XCTAssertNil(monoFont.fontDescriptor.fontAttributes[.featureSettings])

        // Verify CJK fullwidth comma/period retain fullwidth advance metrics (~1.0 em) rather than compressed proportional width.
        let ctBodyFont = FontLoader.bodyNSFont(size: 20, weight: .regular) as CTFont
        let punctuationChars: [UniChar] = [0x3001, 0x3002] // "、", "。"
        let charCount = punctuationChars.count
        var glyphs = [CGGlyph](repeating: 0, count: charCount)
        let mapped = CTFontGetGlyphsForCharacters(ctBodyFont, punctuationChars, &glyphs, charCount)
        XCTAssertTrue(mapped)

        var advances = [CGSize](repeating: .zero, count: charCount)
        _ = CTFontGetAdvancesForGlyphs(ctBodyFont, .horizontal, glyphs, &advances, charCount)
        for advance in advances {
            XCTAssertGreaterThanOrEqual(
                advance.width,
                18.0,
                "Fullwidth Japanese punctuation advance (\(advance.width) pt at 20 pt) must remain fullwidth"
            )
        }
    }
}
