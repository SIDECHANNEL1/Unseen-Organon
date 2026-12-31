import AppKit
import SkydiveCore
import SkydiveUI
import SwiftUI
import XCTest

final class HighConsequenceReviewCardTests: XCTestCase {
    func testCanonicalSection62StringsBadgesAndExpandState() {
        XCTAssertEqual(HighConsequenceReviewCardDescriptor.canonicalTitle, "Confirm High-Consequence Action")
        XCTAssertEqual(HighConsequenceReviewCardDescriptor.approveButtonLabel, "Approve Once")
        XCTAssertEqual(HighConsequenceReviewCardDescriptor.cancelButtonLabel, "Cancel")
        XCTAssertEqual(
            HighConsequenceReviewCardDescriptor.defaultDriftNotice,
            "Target or content changed during review \u{2014} verify updated details"
        )

        let sendDesc = HighConsequenceReviewCardDescriptor(
            consequenceClass: .externalSend,
            actionVerb: "Click",
            targetAppName: "Mail",
            targetWindowTitle: "Compose",
            targetRoleAndLabel: "AXButton: Send",
            recipientOrDestination: "alice@example.com",
            payloadPreview: "Short preview",
            fullPayloadBody: "Full body text here",
            payloadSHA256Badge: "ABCDEF0123456789ABCDEF",
            driftNotice: HighConsequenceReviewCardDescriptor.defaultDriftNotice
        )
        XCTAssertEqual(sendDesc.consequenceBadgeLabel, "External Send")
        XCTAssertEqual(sendDesc.payloadSHA256Badge, "abcdef012345")
        XCTAssertTrue(sendDesc.canExpandFullPayload)
        XCTAssertEqual(sendDesc.driftNotice, HighConsequenceReviewCardDescriptor.defaultDriftNotice)

        let publishDesc = HighConsequenceReviewCardDescriptor(
            consequenceClass: .publicPublish,
            actionVerb: "Click",
            targetAppName: "Safari",
            targetWindowTitle: "Post",
            targetRoleAndLabel: "AXButton: Publish",
            recipientOrDestination: "https://example.com/posts",
            payloadPreview: "Same",
            fullPayloadBody: "Same",
            payloadSHA256Badge: "0123456789ab"
        )
        XCTAssertEqual(publishDesc.consequenceBadgeLabel, "Public Publish")
        XCTAssertFalse(publishDesc.canExpandFullPayload)

        let deleteDesc = HighConsequenceReviewCardDescriptor(
            consequenceClass: .permanentDelete,
            actionVerb: "Type",
            targetAppName: "Terminal",
            targetWindowTitle: "zsh",
            targetRoleAndLabel: "AXTextArea: Shell",
            recipientOrDestination: "/tmp/demo",
            payloadPreview: "rm -rf /tmp/demo",
            fileManifestPaths: ["/tmp/demo/a.txt"],
            totalByteCount: 42,
            payloadSHA256Badge: "1111222233334444",
            fileManifestSHA256Badge: "AAAABBBBCCCCDDDD",
            driftNotice: "   "
        )
        XCTAssertEqual(deleteDesc.consequenceBadgeLabel, "Permanent Delete")
        XCTAssertEqual(deleteDesc.fileManifestSHA256Badge, "aaaabbbbcccc")
        XCTAssertNil(deleteDesc.driftNotice)
    }

    @MainActor
    func testViewInstantiatesAcrossDarkAndLightThemes() {
        _ = NSApplication.shared
        let descriptor = HighConsequenceReviewCardDescriptor(
            consequenceClass: .permanentDelete,
            actionVerb: "Click",
            targetAppName: "Finder",
            targetWindowTitle: "Trash",
            targetRoleAndLabel: "AXButton: Empty Trash",
            recipientOrDestination: "Trash (3 items)",
            payloadPreview: "a.txt, b.txt, c.txt",
            fileManifestPaths: ["a.txt", "b.txt", "c.txt"],
            totalByteCount: 128,
            payloadSHA256Badge: "deadbeef01234567",
            fileManifestSHA256Badge: "feedface98765432"
        )
        for theme in [SkydiveTheme.dark, SkydiveTheme.light] {
            for expanded in [false, true] {
                let view = HighConsequenceReviewCardView(
                    descriptor: descriptor,
                    theme: theme,
                    isPayloadExpanded: expanded,
                    onToggleExpand: {},
                    onApproveOnce: {},
                    onCancel: {}
                )
                XCTAssertEqual(view.descriptor.payloadSHA256Badge, "deadbeef0123")
                XCTAssertTrue(view.descriptor.hasValidDigests)
                XCTAssertEqual(view.isPayloadExpanded, expanded)
                let _ = view.body
            }
        }

        // Invalid/short/non-hex digests fail closed and disable approval.
        for badDigest in ["abc", "zzzzzzzzzzzz", "0123456789ag", ""] {
            let invalid = HighConsequenceReviewCardDescriptor(
                consequenceClass: .permanentDelete, actionVerb: "Delete",
                targetAppName: "Finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton: Empty",
                recipientOrDestination: "Trash", payloadPreview: "x", payloadSHA256Badge: badDigest
            )
            XCTAssertFalse(invalid.hasValidDigests)
            XCTAssertEqual(invalid.payloadSHA256Badge, "invalid-digest")
        }
        let badManifest = HighConsequenceReviewCardDescriptor(
            consequenceClass: .permanentDelete, actionVerb: "Delete",
            targetAppName: "Finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton: Empty",
            recipientOrDestination: "Trash", payloadPreview: "x", payloadSHA256Badge: "0123456789abcdef",
            fileManifestSHA256Badge: "short"
        )
        XCTAssertFalse(badManifest.hasValidDigests)
        XCTAssertEqual(badManifest.fileManifestSHA256Badge, "invalid-digest")

        // Empty fullPayloadBody normalizes to nil so expanded state never shows blank preview.
        let emptyFull = HighConsequenceReviewCardDescriptor(
            consequenceClass: .externalSend, actionVerb: "Send",
            targetAppName: "Mail", targetWindowTitle: "Compose", targetRoleAndLabel: "AXButton: Send",
            recipientOrDestination: "a@b.com", payloadPreview: "preview-kept", fullPayloadBody: "",
            payloadSHA256Badge: "0123456789abcdef"
        )
        XCTAssertNil(emptyFull.fullPayloadBody)
        XCTAssertFalse(emptyFull.canExpandFullPayload)
        let _ = HighConsequenceReviewCardView(
            descriptor: emptyFull, theme: .dark, isPayloadExpanded: true, onToggleExpand: {}, onApproveOnce: {}, onCancel: {}
        ).body

        // Whitespace-only fullPayloadBody normalizes to nil and keeps payloadPreview when expanded.
        let wsFull = HighConsequenceReviewCardDescriptor(
            consequenceClass: .externalSend, actionVerb: "Send",
            targetAppName: "Mail", targetWindowTitle: "Compose", targetRoleAndLabel: "AXButton: Send",
            recipientOrDestination: "a@b.com", payloadPreview: "preview-ws-kept", fullPayloadBody: "   \n\t  ",
            payloadSHA256Badge: "0123456789abcdef"
        )
        XCTAssertNil(wsFull.fullPayloadBody)
        XCTAssertFalse(wsFull.canExpandFullPayload)
        let wsHost = makeHostedCard(
            HighConsequenceReviewCardView(
                descriptor: wsFull, theme: .dark, isPayloadExpanded: true, onToggleExpand: {}, onApproveOnce: {}, onCancel: {}
            ),
            width: 380
        )
        defer { wsHost.window.close() }
        let wsNodes = collectAccessibilityNodes(from: wsHost.view)
        XCTAssertEqual(
            wsNodes["q5.payloadPreview"]?.valueText,
            "preview-ws-kept",
            "Available AX IDs: \(wsNodes.keys.sorted())"
        )

        // Long multi-line expanded payload stays bounded in height and scrollable.
        let longBody = (1...80).map { "Line \($0): payload content awaiting explicit approval" }.joined(separator: "\n")
        let longDesc = HighConsequenceReviewCardDescriptor(
            consequenceClass: .externalSend, actionVerb: "Send",
            targetAppName: "Mail", targetWindowTitle: "Compose", targetRoleAndLabel: "AXButton: Send",
            recipientOrDestination: "alice@example.com", payloadPreview: "Line 1...", fullPayloadBody: longBody,
            payloadSHA256Badge: "0123456789abcdef"
        )
        XCTAssertTrue(longDesc.canExpandFullPayload)
        let longHost = makeHostedCard(
            HighConsequenceReviewCardView(
                descriptor: longDesc, theme: .dark, isPayloadExpanded: true, onToggleExpand: {}, onApproveOnce: {}, onCancel: {}
            ),
            width: 380
        )
        defer { longHost.window.close() }
        let constrainedLongHost = NSHostingView(
            rootView: HighConsequenceReviewCardView(
                descriptor: longDesc, theme: .dark, isPayloadExpanded: true, onToggleExpand: {}, onApproveOnce: {}, onCancel: {}
            ).frame(width: 380)
        )
        constrainedLongHost.layoutSubtreeIfNeeded()
        XCTAssertLessThan(constrainedLongHost.fittingSize.height, 600)
        XCTAssertGreaterThanOrEqual(countScrollViews(in: longHost.view), 1)

        // All 8 long distinct-middle manifest paths are retained and exposed in full inside a scrollable view.
        let manyPaths = (1...8).map { "/Users/demo/archive/sub-\($0)/very/long/nested/directory/target-file.txt" }
        let manyDesc = HighConsequenceReviewCardDescriptor(
            consequenceClass: .permanentDelete, actionVerb: "Delete",
            targetAppName: "Finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton: Empty",
            recipientOrDestination: "/Users/demo/archive", payloadPreview: "8 files", fileManifestPaths: manyPaths,
            totalByteCount: 512, payloadSHA256Badge: "0123456789abcdef", fileManifestSHA256Badge: "fedcba9876543210"
        )
        XCTAssertEqual(manyDesc.fileManifestPaths.count, 8)
        var validApproveCount = 0
        let manifestHost = makeHostedCard(
            HighConsequenceReviewCardView(
                descriptor: manyDesc,
                theme: .dark,
                onApproveOnce: { validApproveCount += 1 },
                onCancel: {}
            ),
            width: 380
        )
        defer { manifestHost.window.close() }
        XCTAssertGreaterThanOrEqual(countScrollViews(in: manifestHost.view), 2)
        let manifestNodes = collectAccessibilityNodes(from: manifestHost.view)
        for (index, path) in manyPaths.enumerated() {
            let match = manifestNodes["q5.fileManifestPath.\(index)"]
            XCTAssertNotNil(match, "Missing manifest row \(index). Available AX IDs: \(manifestNodes.keys.sorted())")
            XCTAssertEqual(match?.valueText, path, "Manifest row \(index) did not preserve full path text")
        }

        // Invalid digest disables [ Approve Once ] and prevents press callback; valid digest enables and fires it.
        let invalidApproveDesc = HighConsequenceReviewCardDescriptor(
            consequenceClass: .permanentDelete, actionVerb: "Delete",
            targetAppName: "Finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton: Empty",
            recipientOrDestination: "Trash", payloadPreview: "x", payloadSHA256Badge: "short"
        )
        XCTAssertFalse(invalidApproveDesc.hasValidDigests)
        var invalidApproveCount = 0
        let invalidHost = makeHostedCard(
            HighConsequenceReviewCardView(
                descriptor: invalidApproveDesc,
                theme: .dark,
                onApproveOnce: { invalidApproveCount += 1 },
                onCancel: {}
            ),
            width: 380
        )
        defer { invalidHost.window.close() }
        let invalidNodes = collectAccessibilityNodes(from: invalidHost.view)
        let invalidApproveNode = invalidNodes["q5.approveOnce"]
        XCTAssertNotNil(invalidApproveNode, "Available AX IDs: \(invalidNodes.keys.sorted())")
        XCTAssertEqual(invalidApproveNode?.isEnabled, false)
        _ = invalidApproveNode?.element.accessibilityPerformPress()
        XCTAssertEqual(invalidApproveCount, 0)

        let validApproveNode = manifestNodes["q5.approveOnce"]
        XCTAssertNotNil(validApproveNode, "Available AX IDs: \(manifestNodes.keys.sorted())")
        XCTAssertEqual(validApproveNode?.isEnabled, true)
        XCTAssertEqual(validApproveNode?.element.accessibilityPerformPress(), true)
        XCTAssertEqual(validApproveCount, 1)
    }

    private struct AXSnapshot {
        let identifier: String
        let role: NSAccessibility.Role?
        let valueText: String
        let isEnabled: Bool
        let element: any NSAccessibilityProtocol
    }

    @MainActor
    private func makeHostedCard<V: View>(_ view: V, width: CGFloat) -> (window: NSWindow, view: NSView) {
        let size = NSSize(width: width, height: 560)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        window.contentView = host
        window.orderFront(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        return (window, host)
    }

    @MainActor
    private func countScrollViews(in view: NSView) -> Int {
        var total = (view is NSScrollView) ? 1 : 0
        for sub in view.subviews { total += countScrollViews(in: sub) }
        return total
    }

    @MainActor
    private func collectAccessibilityNodes(from root: AnyObject) -> [String: AXSnapshot] {
        var table: [String: AXSnapshot] = [:]
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: AnyObject) {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return }
            if let el = node as? (any NSAccessibilityProtocol) {
                if let id = el.accessibilityIdentifier(), !id.isEmpty {
                    let role = el.accessibilityRole()
                    let value = (el.accessibilityValue() as? String)
                        ?? el.accessibilityLabel()
                        ?? el.accessibilityTitle()
                        ?? ""
                    let snapshot = AXSnapshot(
                        identifier: id,
                        role: role,
                        valueText: value,
                        isEnabled: el.isAccessibilityEnabled(),
                        element: el
                    )
                    if let existing = table[id] {
                        let isInteractive = (role == .button)
                        let existingInteractive = (existing.role == .button)
                        if !existingInteractive && isInteractive {
                            table[id] = snapshot
                        } else if existing.valueText.isEmpty && !snapshot.valueText.isEmpty {
                            table[id] = snapshot
                        }
                    } else {
                        table[id] = snapshot
                    }
                }
                if let children = el.accessibilityChildren() {
                    for child in children { walk(child as AnyObject) }
                }
                if let contents = el.accessibilityContents() {
                    for item in contents { walk(item as AnyObject) }
                }
            }
            if let view = node as? NSView {
                for sub in view.subviews { walk(sub) }
            }
        }
        walk(root)
        return table
    }
}
