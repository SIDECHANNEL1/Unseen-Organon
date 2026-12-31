import AppKit
import SkydiveCore
import SwiftUI

/// Pure display descriptor for the Q5 inline high-consequence review card (`docs/DESIGN.md` §4.7.1, §6.2).
///
/// Decoupled from `SkydiveMotor` so `SkydiveUI` remains strictly dependent only on
/// `{SkydiveCore, SkydiveOrchestrator}`.
public struct HighConsequenceReviewCardDescriptor: Sendable, Equatable {
    public static let canonicalTitle: String =
        SessionStatePresentation.resolve(for: .awaitingApproval, modality: .text).inlineBannerTitle
        ?? "Confirm High-Consequence Action"
    public static let approveButtonLabel: String = InlineControlID.approveOnce.label
    public static let cancelButtonLabel: String = InlineControlID.cancelReview.label
    public static let defaultDriftNotice: String =
        "Target or content changed during review \u{2014} verify updated details"

    public let consequenceClass: ConsequenceClass
    public let actionVerb: String
    public let targetAppName: String
    public let targetWindowTitle: String
    public let targetRoleAndLabel: String
    public let recipientOrDestination: String
    public let payloadPreview: String
    public let fullPayloadBody: String?
    public let fileManifestPaths: [String]
    public let totalByteCount: Int64?
    public let payloadSHA256Badge: String
    public let fileManifestSHA256Badge: String?
    public let hasValidPayloadDigest: Bool
    public let hasValidManifestDigest: Bool
    public let driftNotice: String?

    public var hasValidDigests: Bool { hasValidPayloadDigest && hasValidManifestDigest }

    private static func validatedDigestBadge(_ raw: String) -> (badge: String, valid: Bool) {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isValidHex = lower.count >= 12 && lower.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0)
        }
        return isValidHex ? (String(lower.prefix(12)), true) : ("invalid-digest", false)
    }

    public init(
        consequenceClass: ConsequenceClass,
        actionVerb: String,
        targetAppName: String,
        targetWindowTitle: String,
        targetRoleAndLabel: String,
        recipientOrDestination: String,
        payloadPreview: String,
        fullPayloadBody: String? = nil,
        fileManifestPaths: [String] = [],
        totalByteCount: Int64? = nil,
        payloadSHA256Badge: String,
        fileManifestSHA256Badge: String? = nil,
        driftNotice: String? = nil
    ) {
        self.consequenceClass = consequenceClass
        self.actionVerb = actionVerb
        self.targetAppName = targetAppName
        self.targetWindowTitle = targetWindowTitle
        self.targetRoleAndLabel = targetRoleAndLabel
        self.recipientOrDestination = recipientOrDestination
        self.payloadPreview = payloadPreview
        let trimmedFull = fullPayloadBody?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fullPayloadBody = (trimmedFull?.isEmpty == false) ? fullPayloadBody : nil
        self.fileManifestPaths = fileManifestPaths
        self.totalByteCount = totalByteCount
        let payloadCheck = Self.validatedDigestBadge(payloadSHA256Badge)
        self.payloadSHA256Badge = payloadCheck.badge
        self.hasValidPayloadDigest = payloadCheck.valid
        if let rawManifest = fileManifestSHA256Badge {
            let manifestCheck = Self.validatedDigestBadge(rawManifest)
            self.fileManifestSHA256Badge = manifestCheck.badge
            self.hasValidManifestDigest = manifestCheck.valid
        } else {
            self.fileManifestSHA256Badge = nil
            self.hasValidManifestDigest = true
        }
        self.driftNotice = driftNotice?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
            ? nil
            : driftNotice
    }

    public var consequenceBadgeLabel: String {
        switch consequenceClass {
        case .none:
            return "Review Required"
        case .externalSend:
            return "External Send"
        case .publicPublish:
            return "Public Publish"
        case .permanentDelete:
            return "Permanent Delete"
        }
    }

    public var canExpandFullPayload: Bool {
        guard let full = fullPayloadBody, !full.isEmpty else { return false }
        return full != payloadPreview
    }
}

/// Non-modal opaque inline Q5 review card displayed inside the Skydive HUD.
/// Uses zero modal/alert/dialog/blur APIs and honours Reduce Motion.
@MainActor
public struct HighConsequenceReviewCardView: View {
    public let descriptor: HighConsequenceReviewCardDescriptor
    public let theme: SkydiveTheme
    public let isPayloadExpanded: Bool
    public let onToggleExpand: (() -> Void)?
    public let reduceMotionOverride: Bool?
    public let onApproveOnce: () -> Void
    public let onCancel: () -> Void

    private var reduceMotion: Bool {
        reduceMotionOverride ?? SkydiveTheme.isSystemReduceMotionEnabled
    }

    public init(
        descriptor: HighConsequenceReviewCardDescriptor,
        theme: SkydiveTheme = .dark,
        isPayloadExpanded: Bool = false,
        onToggleExpand: (() -> Void)? = nil,
        reduceMotionOverride: Bool? = nil,
        onApproveOnce: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.descriptor = descriptor
        self.theme = theme
        self.isPayloadExpanded = isPayloadExpanded
        self.onToggleExpand = onToggleExpand
        self.reduceMotionOverride = reduceMotionOverride
        self.onApproveOnce = onApproveOnce
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow
            if let drift = descriptor.driftNotice {
                driftBanner(drift)
            }
            metadataRows
            payloadSection
            if !descriptor.fileManifestPaths.isEmpty {
                manifestSection
            }
            digestRow
            actionRow
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.accentPink.color, lineWidth: 1.5)
        )
        .animation(
            reduceMotion ? nil : .easeOut(duration: Double(SkydiveTheme.standardTransitionDurationMs) / 1000.0),
            value: isPayloadExpanded
        )
        .background(
            reviewCardAXBridge
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.q5ReviewCard")
    }

    private var reviewCardAXBridge: SkydiveAXBridgeRepresentable {
        let desc = descriptor
        let expanded = isPayloadExpanded
        let toggle = onToggleExpand
        let approve = onApproveOnce
        let cancel = onCancel
        return SkydiveAXBridgeRepresentable {
            let showFull = expanded && desc.canExpandFullPayload
            let previewText = showFull ? (desc.fullPayloadBody ?? desc.payloadPreview) : desc.payloadPreview
            var nodes: [NSView] = [
                SkydiveAXTextNode(identifier: "q5.title", text: HighConsequenceReviewCardDescriptor.canonicalTitle),
                SkydiveAXTextNode(identifier: "q5.payloadPreview", text: previewText),
                SkydiveAXTextNode(identifier: "q5.payloadSHA256", text: "SHA-256: \(desc.payloadSHA256Badge)")
            ]
            if let manifestBadge = desc.fileManifestSHA256Badge {
                nodes.append(SkydiveAXTextNode(identifier: "q5.manifestSHA256", text: "Manifest: \(manifestBadge)"))
            }
            for (index, path) in desc.fileManifestPaths.enumerated() {
                nodes.append(SkydiveAXTextNode(identifier: "q5.fileManifestPath.\(index)", text: path))
            }
            if desc.canExpandFullPayload, let toggle {
                nodes.append(SkydiveAXButtonNode(
                    identifier: "q5.expandPayload",
                    label: showFull ? "Collapse payload" : "Show full payload",
                    isEnabledFlag: true,
                    actionHandler: { toggle() }
                ))
            }
            nodes.append(SkydiveAXButtonNode(
                identifier: "q5.approveOnce",
                label: HighConsequenceReviewCardDescriptor.approveButtonLabel,
                isEnabledFlag: desc.hasValidDigests,
                actionHandler: { approve() }
            ))
            nodes.append(SkydiveAXButtonNode(
                identifier: "q5.cancel",
                label: HighConsequenceReviewCardDescriptor.cancelButtonLabel,
                isEnabledFlag: true,
                actionHandler: { cancel() }
            ))
            let sig = [
                desc.consequenceClass.rawValue,
                desc.payloadPreview,
                desc.fullPayloadBody ?? "",
                desc.payloadSHA256Badge,
                desc.fileManifestSHA256Badge ?? "",
                desc.hasValidDigests ? "1" : "0",
                expanded ? "1" : "0",
                toggle != nil ? "1" : "0",
                desc.fileManifestPaths.joined(separator: "\u{1F}")
            ].joined(separator: "|")
            return (signature: sig, nodes: nodes)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(theme.accentPink.color)
                .frame(width: 8, height: 8)
            Text(HighConsequenceReviewCardDescriptor.canonicalTitle)
                .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)
                .accessibilityIdentifier("q5.title")
            Spacer(minLength: 4)
            Text(descriptor.consequenceBadgeLabel)
                .font(FontLoader.monoFont(size: 10))
                .foregroundStyle(theme.surfacePrimary.color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(theme.accentPink.color))
                .accessibilityIdentifier("q5.classBadge")
        }
    }

    private func driftBanner(_ message: String) -> some View {
        Text(message)
            .font(FontLoader.bodyFont(size: 11, weight: .medium))
            .foregroundStyle(theme.inkPrimary.color)
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(theme.surfacePrimary.color))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(theme.accentAmber.color, lineWidth: 1.0))
            .accessibilityIdentifier("q5.driftNotice")
    }

    private var metadataRows: some View {
        VStack(alignment: .leading, spacing: 3) {
            labeledRow("Action", value: "\(descriptor.actionVerb) (\(descriptor.targetRoleAndLabel))", id: "q5.action")
            labeledRow("Target", value: "\(descriptor.targetAppName) \u{2014} \(descriptor.targetWindowTitle)", id: "q5.target")
            labeledRow("Destination", value: descriptor.recipientOrDestination, id: "q5.destination")
        }
    }

    private var payloadSection: some View {
        let showFull = isPayloadExpanded && descriptor.canExpandFullPayload
        return VStack(alignment: .leading, spacing: 4) {
            ScrollView(.vertical) {
                Text(showFull ? (descriptor.fullPayloadBody ?? descriptor.payloadPreview) : descriptor.payloadPreview)
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkPrimary.color)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("q5.payloadPreview")
            }
            .frame(maxHeight: showFull ? 180 : 96)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(theme.surfacePrimary.color))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(theme.border.color, lineWidth: 1.0))

            if descriptor.canExpandFullPayload, let onToggleExpand {
                Button(showFull ? "Collapse payload" : "Show full payload", action: onToggleExpand)
                    .buttonStyle(.plain)
                    .font(FontLoader.bodyFont(size: 11, weight: .medium))
                    .foregroundStyle(theme.accentCyan.color)
                    .accessibilityIdentifier("q5.expandPayload")
            }
        }
    }

    private var manifestSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            let count = descriptor.fileManifestPaths.count
            let bytesSuffix = descriptor.totalByteCount.map { " (\($0) bytes)" } ?? ""
            Text("Files (\(count))\(bytesSuffix)")
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.inkSecondary.color)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(descriptor.fileManifestPaths.enumerated()), id: \.offset) { index, path in
                        Text(path)
                            .font(FontLoader.monoFont(size: 10))
                            .foregroundStyle(theme.inkPrimary.color)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("q5.fileManifestPath.\(index)")
                    }
                }
            }
            .frame(maxHeight: 120)
        }
        .accessibilityIdentifier("q5.fileManifest")
    }

    private var digestRow: some View {
        HStack(spacing: 8) {
            Text("SHA-256: \(descriptor.payloadSHA256Badge)")
                .font(FontLoader.monoFont(size: 10))
                .foregroundStyle(theme.inkSecondary.color)
                .accessibilityIdentifier("q5.payloadSHA256")
            if let manifestBadge = descriptor.fileManifestSHA256Badge {
                Text("Manifest: \(manifestBadge)")
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(theme.inkSecondary.color)
                    .accessibilityIdentifier("q5.manifestSHA256")
            }
            Spacer(minLength: 0)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button(action: onApproveOnce) {
                Text(HighConsequenceReviewCardDescriptor.approveButtonLabel)
                    .font(FontLoader.monoFont(size: 12))
            }
            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .activeCyan, cornerRadius: 5, horizontalPadding: 10, verticalPadding: 5))
            .disabled(!descriptor.hasValidDigests)
            .accessibilityIdentifier("q5.approveOnce")

            Button(action: onCancel) {
                Text(HighConsequenceReviewCardDescriptor.cancelButtonLabel)
                    .font(FontLoader.monoFont(size: 12))
            }
            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .pinkStop, cornerRadius: 5, horizontalPadding: 10, verticalPadding: 5))
            .accessibilityIdentifier("q5.cancel")

            Spacer(minLength: 0)
        }
    }

    private func labeledRow(_ label: String, value: String, id: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(label):")
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.inkSecondary.color)
            Text(value)
                .font(FontLoader.monoFont(size: 11))
                .foregroundStyle(theme.inkPrimary.color)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(id)
        }
    }
}
