import AppKit
import CoreFoundation
import CoreText
import Foundation
import SwiftUI

public enum BundledFontAsset: String, Sendable, Equatable, Hashable, CaseIterable {
    case ibmPlexSansJPRegular = "IBMPlexSansJP-Regular.otf"
    case ibmPlexSansJPMedium = "IBMPlexSansJP-Medium.otf"
    case ibmPlexSansJPSemiBold = "IBMPlexSansJP-SemiBold.otf"
    case shareTechMonoRegular = "ShareTechMono-Regular.ttf"

    public var resourceStem: String {
        switch self {
        case .ibmPlexSansJPRegular:
            return "IBMPlexSansJP-Regular"
        case .ibmPlexSansJPMedium:
            return "IBMPlexSansJP-Medium"
        case .ibmPlexSansJPSemiBold:
            return "IBMPlexSansJP-SemiBold"
        case .shareTechMonoRegular:
            return "ShareTechMono-Regular"
        }
    }

    public var fileExtension: String {
        switch self {
        case .ibmPlexSansJPRegular, .ibmPlexSansJPMedium, .ibmPlexSansJPSemiBold:
            return "otf"
        case .shareTechMonoRegular:
            return "ttf"
        }
    }

    public var fallbackPostScriptName: String {
        resourceStem
    }
}

public enum SkydiveFontWeight: String, Sendable, Equatable, Hashable, CaseIterable {
    case regular
    case medium
    case semiBold

    public var asset: BundledFontAsset {
        switch self {
        case .regular:
            return .ibmPlexSansJPRegular
        case .medium:
            return .ibmPlexSansJPMedium
        case .semiBold:
            return .ibmPlexSansJPSemiBold
        }
    }

    public var appKitWeight: NSFont.Weight {
        switch self {
        case .regular:
            return .regular
        case .medium:
            return .medium
        case .semiBold:
            return .semibold
        }
    }
}

public struct FontRegistrationReport: Sendable, Equatable {
    public let resolvedURLs: [BundledFontAsset: URL]
    public let postScriptNames: [BundledFontAsset: String]
    public let registeredAssets: Set<BundledFontAsset>

    public init(
        resolvedURLs: [BundledFontAsset: URL],
        postScriptNames: [BundledFontAsset: String],
        registeredAssets: Set<BundledFontAsset>
    ) {
        self.resolvedURLs = resolvedURLs
        self.postScriptNames = postScriptNames
        self.registeredAssets = registeredAssets
    }

    public var allBundledFontsRegistered: Bool {
        registeredAssets.count == BundledFontAsset.allCases.count
    }

    public func postScriptName(for asset: BundledFontAsset) -> String {
        postScriptNames[asset] ?? asset.fallbackPostScriptName
    }
}

public enum FontLoader {
    private static let defaultReport: FontRegistrationReport = registerFromBundles(defaultBundles())

    public static func defaultBundles() -> [Bundle] {
        var bundles: [Bundle] = [Bundle.module]
        if Bundle.main.bundleURL != Bundle.module.bundleURL {
            bundles.append(Bundle.main)
        }
        if let mainResourcesURL = Bundle.main.resourceURL {
            let packagedModuleBundleURL = mainResourcesURL.appendingPathComponent("Skydive_SkydiveUI.bundle")
            if let packagedBundle = Bundle(url: packagedModuleBundleURL),
               !bundles.contains(where: { $0.bundleURL == packagedBundle.bundleURL }) {
                bundles.append(packagedBundle)
            }
        }
        return bundles
    }

    @discardableResult
    public static func registerBundledFonts(additionalBundles: [Bundle] = []) -> FontRegistrationReport {
        if additionalBundles.isEmpty {
            return defaultReport
        }
        var combined = defaultBundles()
        for bundle in additionalBundles where !combined.contains(where: { $0.bundleURL == bundle.bundleURL }) {
            combined.append(bundle)
        }
        return registerFromBundles(combined)
    }

    public static func resolveFontURLs(in bundles: [Bundle] = defaultBundles()) -> [BundledFontAsset: URL] {
        let candidateSubdirectories: [String?] = ["Fonts", "Resources/Fonts", nil]
        var resolved: [BundledFontAsset: URL] = [:]

        for asset in BundledFontAsset.allCases {
            var matchedURL: URL?
            for bundle in bundles where matchedURL == nil {
                for subdirectory in candidateSubdirectories where matchedURL == nil {
                    if let url = bundle.url(
                        forResource: asset.resourceStem,
                        withExtension: asset.fileExtension,
                        subdirectory: subdirectory
                    ) {
                        matchedURL = url
                    }
                }
                if matchedURL == nil, let resourceRoot = bundle.resourceURL {
                    let directFontsPath = resourceRoot
                        .appendingPathComponent("Fonts", isDirectory: true)
                        .appendingPathComponent(asset.rawValue, isDirectory: false)
                    if FileManager.default.fileExists(atPath: directFontsPath.path) {
                        matchedURL = directFontsPath
                    }
                }
            }
            if let matchedURL {
                resolved[asset] = matchedURL
            }
        }

        return resolved
    }

    public static func postScriptName(for asset: BundledFontAsset) -> String {
        defaultReport.postScriptName(for: asset)
    }

    /// Creates a bundled IBM Plex Sans JP NSFont without OpenType proportional punctuation feature overrides.
    public static func bodyNSFont(size: CGFloat, weight: SkydiveFontWeight = .regular) -> NSFont {
        let report = defaultReport
        let psName = report.postScriptName(for: weight.asset)
        if let font = makeUnmodifiedNSFont(postScriptName: psName, size: size) {
            return font
        }
        return NSFont.systemFont(ofSize: size, weight: weight.appKitWeight)
    }

    /// Creates a bundled ShareTechMono-Regular NSFont without OpenType feature overrides.
    public static func monoNSFont(size: CGFloat) -> NSFont {
        let report = defaultReport
        let psName = report.postScriptName(for: .shareTechMonoRegular)
        if let font = makeUnmodifiedNSFont(postScriptName: psName, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Creates a bundled IBM Plex Sans JP SwiftUI Font preserving native CJK fullwidth punctuation metrics.
    public static func bodyFont(size: CGFloat, weight: SkydiveFontWeight = .regular) -> Font {
        let psName = defaultReport.postScriptName(for: weight.asset)
        return Font.custom(psName, fixedSize: size)
    }

    /// Creates a bundled ShareTechMono-Regular SwiftUI Font.
    public static func monoFont(size: CGFloat) -> Font {
        let psName = defaultReport.postScriptName(for: .shareTechMonoRegular)
        return Font.custom(psName, fixedSize: size)
    }

    private static func makeUnmodifiedNSFont(postScriptName: String, size: CGFloat) -> NSFont? {
        let baseAttributes: [NSFontDescriptor.AttributeName: Any] = [
            .name: postScriptName,
            .size: size
        ]
        let descriptor = NSFontDescriptor(fontAttributes: baseAttributes)
        guard let font = NSFont(descriptor: descriptor, size: size),
              font.fontName.caseInsensitiveCompare(postScriptName) == .orderedSame else {
            return NSFont(name: postScriptName, size: size)
        }
        return font
    }

    private static func registerFromBundles(_ bundles: [Bundle]) -> FontRegistrationReport {
        let resolvedURLs = resolveFontURLs(in: bundles)
        var postScriptNames: [BundledFontAsset: String] = [:]
        var registeredAssets: Set<BundledFontAsset> = []

        for asset in BundledFontAsset.allCases {
            guard let url = resolvedURLs[asset] else {
                continue
            }

            let inspectedName = inspectPostScriptName(at: url) ?? asset.fallbackPostScriptName
            postScriptNames[asset] = inspectedName

            var unmanagedError: Unmanaged<CFError>?
            let registered = CTFontManagerRegisterFontsForURL(
                url as CFURL,
                .process,
                &unmanagedError
            )

            if registered {
                registeredAssets.insert(asset)
            } else if let cfError = unmanagedError?.takeRetainedValue() {
                let code = CFErrorGetCode(cfError)
                // CoreText error codes 105 (alreadyRegistered) and 305 (duplicatedName) confirm active registration.
                if code == CTFontManagerError.alreadyRegistered.rawValue
                    || code == CTFontManagerError.duplicatedName.rawValue
                    || NSFont(name: inspectedName, size: 13) != nil {
                    registeredAssets.insert(asset)
                }
            } else if NSFont(name: inspectedName, size: 13) != nil {
                registeredAssets.insert(asset)
            }
        }

        return FontRegistrationReport(
            resolvedURLs: resolvedURLs,
            postScriptNames: postScriptNames,
            registeredAssets: registeredAssets
        )
    }

    private static func inspectPostScriptName(at url: URL) -> String? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let firstDescriptor = descriptors.first,
              let rawName = CTFontDescriptorCopyAttribute(firstDescriptor, kCTFontNameAttribute) as? String,
              !rawName.isEmpty else {
            return nil
        }
        return rawName
    }
}
