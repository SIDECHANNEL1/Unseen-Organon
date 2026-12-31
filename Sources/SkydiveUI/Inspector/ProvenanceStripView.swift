import SkydiveCore
import SwiftUI

public struct ProvenanceStripFields: Sendable, Equatable {
    public let brainValue: String
    public let payerValue: String
    public let sentValue: String
    public let motorValue: String
    public let externalHopWarning: String?
    public let vertexADCDisclosure: VertexADCStatusSummary?

    public init(badge: ProvenanceBadge) {
        self.brainValue = badge.brainLabel
        self.payerValue = badge.payerLabel
        self.sentValue = badge.formattedSentSummary
        self.motorValue = badge.motorEnvironmentLabel
        self.externalHopWarning = badge.externalHopWarning
        self.vertexADCDisclosure = badge.vertexADCDisclosure
    }

    public var vertexADCDisplayText: String? {
        guard let adc = vertexADCDisclosure else { return nil }
        let principal = adc.principalHint.map { " (\($0))" } ?? ""
        let scopes = adc.resolvedScopes.isEmpty ? "token-governed" : adc.resolvedScopes.joined(separator: ",")
        return "ADC: \(adc.projectID)/\(adc.location) | \(adc.credentialSourceLabel)/\(adc.credentialType)\(principal) | scopes: \(scopes) | \(adc.billingProjectNotice)"
    }

    public var brainDisplayText: String {
        "Brain: \(brainValue)"
    }

    public var payerDisplayText: String {
        "Payer: \(payerValue)"
    }

    public var sentDisplayText: String {
        "Sent: \(sentValue)"
    }

    public var motorDisplayText: String {
        "Motor: \(motorValue)"
    }

    public var orderedDisplayFields: [String] {
        [brainDisplayText, payerDisplayText, sentDisplayText, motorDisplayText]
    }
}

@MainActor
public struct ProvenanceStripView: View {
    public let badge: ProvenanceBadge
    public let theme: SkydiveTheme
    public let isInspectorExpanded: Bool
    public let onToggleInspector: (() -> Void)?

    public init(
        badge: ProvenanceBadge,
        theme: SkydiveTheme = .dark,
        isInspectorExpanded: Bool = false,
        onToggleInspector: (() -> Void)? = nil
    ) {
        self.badge = badge
        self.theme = theme
        self.isInspectorExpanded = isInspectorExpanded
        self.onToggleInspector = onToggleInspector
    }

    public static func describe(_ badge: ProvenanceBadge) -> ProvenanceStripFields {
        ProvenanceStripFields(badge: badge)
    }

    public var body: some View {
        let fields = Self.describe(badge)

        HStack(spacing: 6) {
            staticFieldChip(title: "Brain", value: fields.brainValue)

            if let warning = fields.externalHopWarning, !warning.isEmpty {
                Text(warning)
                    .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                    .foregroundStyle(theme.accentAmber.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(theme.surfaceElevated.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(theme.accentAmber.color, lineWidth: 1)
                    )
                    .accessibilityIdentifier("provenance.externalHopWarning")
            }

            staticFieldChip(title: "Payer", value: fields.payerValue)

            if let adcText = fields.vertexADCDisplayText {
                Text(adcText)
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(theme.accentCyan.color)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(theme.surfaceElevated.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(theme.border.color, lineWidth: 1)
                    )
                    .accessibilityIdentifier("provenance.vertexADCDisclosure")
                    .accessibilityLabel(adcText)
            }

            if let onToggleInspector {
                Button(action: onToggleInspector) {
                    HStack(spacing: 4) {
                        Text("Sent:")
                            .font(FontLoader.bodyFont(size: 11, weight: .medium))
                            .foregroundStyle(theme.inkSecondary.color)
                        Text(fields.sentValue)
                            .font(FontLoader.monoFont(size: 11))
                            .foregroundStyle(isInspectorExpanded ? theme.accentCyan.color : theme.inkPrimary.color)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: isInspectorExpanded ? .activeCyan : .neutral,
                        cornerRadius: 5,
                        horizontalPadding: 6,
                        verticalPadding: 3
                    )
                )
                .accessibilityIdentifier("provenance.sentInspectorToggle")
                .accessibilityLabel(fields.sentDisplayText)
            } else {
                staticFieldChip(title: "Sent", value: fields.sentValue)
            }

            staticFieldChip(title: "Motor", value: fields.motorValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("provenance.strip")
    }

    private func staticFieldChip(title: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text("\(title):")
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.inkSecondary.color)
            Text(value)
                .font(FontLoader.monoFont(size: 11))
                .foregroundStyle(theme.inkPrimary.color)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(theme.border.color, lineWidth: 1)
        )
    }
}
