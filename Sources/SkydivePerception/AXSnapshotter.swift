import CoreGraphics
import Foundation
import SkydiveCore

public struct AXSnapshotter: PerceptionCapturing, Sendable {
    public let registry: AXElementRegistry
    public let configuration: AXWalkConfiguration

    public init(
        registry: AXElementRegistry = AXElementRegistry(),
        configuration: AXWalkConfiguration = .m1Default
    ) {
        self.registry = registry
        self.configuration = configuration
    }

    public func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        await registry.captureFrontmostSnapshot(epoch: epoch, configuration: configuration)
    }
}

// MARK: - Actor-Isolated Frontmost Walk on AXElementRegistry

extension AXElementRegistry {
    public func captureFrontmostSnapshot(
        epoch: UInt64,
        configuration: AXWalkConfiguration = .m1Default
    ) -> ObservationSnapshot {
        switch storage {
        case .live(let engine):
            return engine.captureFrontmostSnapshot(epoch: epoch, configuration: configuration)
        case .test(let engine):
            return engine.captureFrontmostSnapshot(epoch: epoch, configuration: configuration)
        }
    }
}

// MARK: - Non-Generic Role Classification Constants

private enum AXRoleClassification {
    static let overlayRoles: Set<String> = [
        "AXSheet",
        "AXPopover",
        "AXMenu",
        "AXDrawer"
    ]

    static let overlaySubroles: Set<String> = [
        "AXDialog",
        "AXSystemDialog",
        "AXFloatingWindow"
    ]

    static let nonCandidateStructuralRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXMenuBar",
        "AXMenu"
    ]

    static let layoutWrapperRoles: Set<String> = [
        "AXGroup",
        "AXSplitGroup",
        "AXLayoutArea",
        "AXScrollArea",
        "AXToolbar",
        "AXUnknown"
    ]

    static let visibleChildrenPreferredRoles: Set<String> = [
        "AXTable",
        "AXOutline",
        "AXList",
        "AXGrid",
        "AXBrowser"
    ]
}

// MARK: - Bounded Walk Implementation (40 ms Per-Call IPC + 80 ms Walk Cap + <= 600 Nodes + Fail-Closed AXManualAccessibility Probe)

extension GenericAXRegistryEngine {
    private struct WalkQueueItem {
        var handle: Backend.Handle
        var inheritedWindowID: UInt32
        var parentRole: String?
        var parentWasSelected: Bool
        var isOverlaySubtree: Bool
        var isPreferredWindowRoot: Bool
    }

    private struct TwoLaneWalkQueue {
        private var highPriority: [WalkQueueItem] = []
        private var highHead: Int = 0
        private var normalPriority: [WalkQueueItem] = []
        private var normalHead: Int = 0

        var isEmpty: Bool {
            highHead >= highPriority.count && normalHead >= normalPriority.count
        }

        mutating func enqueue(_ item: WalkQueueItem, highPriority isHigh: Bool) {
            if isHigh {
                highPriority.append(item)
            } else {
                normalPriority.append(item)
            }
        }

        mutating func popNext() -> WalkQueueItem? {
            if highHead < highPriority.count {
                let item = highPriority[highHead]
                highHead += 1
                return item
            }
            if normalHead < normalPriority.count {
                let item = normalPriority[normalHead]
                normalHead += 1
                return item
            }
            return nil
        }
    }

    private struct BoundedWalkPassOutcome {
        var candidates: [CandidateElement]
        var isPartial: Bool
        var resolvedPrimaryWindowID: UInt32?
        var resolvedPrimaryWindowTitle: String?
        var resolvedPrimaryWindowAXRectPt: CGRect?
    }

    func captureFrontmostSnapshot(
        epoch: UInt64,
        configuration: AXWalkConfiguration
    ) -> ObservationSnapshot {
        let capturedAtTicks = clock.nowTicks()
        let walkStartNs = clock.nowNanoseconds()
        let walkDeadlineNs = walkStartNs &+ configuration.totalWalkDeadlineNanoseconds

        beginEpoch(epoch)

        let selfPID = backend.currentProcessID()
        let excludePID: Int32? = configuration.excludeCurrentProcess ? selfPID : nil
        let windows = backend.onScreenWindows()

        guard let frontmostApp = backend.frontmostApplication(
            excludePID: excludePID,
            onScreenWindows: windows
        ) else {
            return ObservationSnapshot(
                epoch: epoch,
                capturedAtContinuousTicks: capturedAtTicks
            )
        }

        let appWindows = windows.filter { $0.ownerPID == frontmostApp.pid }
        let fallbackWindow = appWindows.first(where: { $0.layer == 0 }) ?? appWindows.first
        let fallbackWindowBoundsPt = Self.validPositiveRect(fallbackWindow?.boundsQuartzPt)

        if clock.nowNanoseconds() >= walkDeadlineNs {
            return ObservationSnapshot(
                epoch: epoch,
                capturedAtContinuousTicks: capturedAtTicks,
                frontmostPID: frontmostApp.pid,
                frontmostBundleID: frontmostApp.bundleID,
                frontmostAppName: frontmostApp.localizedName,
                windowID: fallbackWindow?.windowID,
                windowTitle: fallbackWindow?.title,
                isPartialSnapshot: true,
                candidates: [],
                roiCrop: nil,
                windowBoundsQuartzPt: fallbackWindowBoundsPt
            )
        }

        guard let appElement = backend.createApplicationElement(pid: frontmostApp.pid) else {
            return ObservationSnapshot(
                epoch: epoch,
                capturedAtContinuousTicks: capturedAtTicks,
                frontmostPID: frontmostApp.pid,
                frontmostBundleID: frontmostApp.bundleID,
                frontmostAppName: frontmostApp.localizedName,
                windowID: fallbackWindow?.windowID,
                windowTitle: fallbackWindow?.title,
                isPartialSnapshot: false,
                candidates: [],
                roiCrop: nil,
                windowBoundsQuartzPt: fallbackWindowBoundsPt
            )
        }

        if case .failure(let timeoutErr) = backend.setMessagingTimeout(
            appElement,
            timeoutSeconds: configuration.perCallIPCTimeoutSeconds
        ), timeoutErr == .apiDisabled {
            return ObservationSnapshot(
                epoch: epoch,
                capturedAtContinuousTicks: capturedAtTicks,
                frontmostPID: frontmostApp.pid,
                frontmostBundleID: frontmostApp.bundleID,
                frontmostAppName: frontmostApp.localizedName,
                windowID: fallbackWindow?.windowID,
                windowTitle: fallbackWindow?.title,
                isPartialSnapshot: false,
                candidates: [],
                roiCrop: nil,
                windowBoundsQuartzPt: fallbackWindowBoundsPt
            )
        }

        let rootsResult = backend.copyRoots(
            appElement: appElement,
            pid: frontmostApp.pid,
            timeoutSeconds: configuration.perCallIPCTimeoutSeconds
        )

        let roots: AXBackendRootCollection<Backend.Handle>
        switch rootsResult {
        case .success(let fetchedRoots):
            roots = fetchedRoots
        case .failure(let ipcError):
            return ObservationSnapshot(
                epoch: epoch,
                capturedAtContinuousTicks: capturedAtTicks,
                frontmostPID: frontmostApp.pid,
                frontmostBundleID: frontmostApp.bundleID,
                frontmostAppName: frontmostApp.localizedName,
                windowID: fallbackWindow?.windowID,
                windowTitle: fallbackWindow?.title,
                isPartialSnapshot: ipcError == .ipcTimeout,
                candidates: [],
                roiCrop: nil,
                windowBoundsQuartzPt: fallbackWindowBoundsPt
            )
        }

        var visitedCount = 0
        var passOutcome = runBoundedRootWalk(
            roots: roots,
            appElement: appElement,
            frontmostApp: frontmostApp,
            appWindows: appWindows,
            epoch: epoch,
            configuration: configuration,
            walkDeadlineNs: walkDeadlineNs,
            visitedCount: &visitedCount
        )

        // Dormant Electron/Chromium probe (DESIGN.md §4.2; M2_PLAN.md §1.1 #3, §7.1 #1):
        // Only when the initial window root walk yields 0 child controls while a window is present,
        // execute one best-effort <= 0.04 s `AXManualAccessibility = true` probe and re-walk within
        // the remaining 80 ms total walk budget. Fails closed on unsupported attribute / timeout / empty tree.
        let hasWindowPresence = !appWindows.isEmpty
            || roots.focusedWindow != nil
            || roots.mainWindow != nil
            || !roots.windows.isEmpty

        if passOutcome.candidates.isEmpty,
           !passOutcome.isPartial,
           hasWindowPresence,
           visitedCount < configuration.maxVisitedNodes {
            let nowBeforeProbeNs = clock.nowNanoseconds()
            if nowBeforeProbeNs < walkDeadlineNs {
                let remainingProbeSeconds = Float(Double(walkDeadlineNs - nowBeforeProbeNs) / 1_000_000_000.0)
                let probeTimeoutSeconds = min(
                    min(configuration.perCallIPCTimeoutSeconds, AXElementRegistry.defaultManualAccessibilityTimeoutSeconds),
                    max(0.001, remainingProbeSeconds)
                )

                let manualProbeResult = backend.setManualAccessibility(
                    appElement,
                    enabled: true,
                    timeoutSeconds: probeTimeoutSeconds
                )

                switch manualProbeResult {
                case .success:
                    let nowAfterProbeNs = clock.nowNanoseconds()
                    if nowAfterProbeNs < walkDeadlineNs,
                       visitedCount < configuration.maxVisitedNodes {
                        let remainingRootSeconds = Float(Double(walkDeadlineNs - nowAfterProbeNs) / 1_000_000_000.0)
                        let refreshTimeout = min(
                            configuration.perCallIPCTimeoutSeconds,
                            max(0.001, remainingRootSeconds)
                        )
                        if case .success(let refreshedRoots) = backend.copyRoots(
                            appElement: appElement,
                            pid: frontmostApp.pid,
                            timeoutSeconds: refreshTimeout
                        ) {
                            let retryOutcome = runBoundedRootWalk(
                                roots: refreshedRoots,
                                appElement: appElement,
                                frontmostApp: frontmostApp,
                                appWindows: appWindows,
                                epoch: epoch,
                                configuration: configuration,
                                walkDeadlineNs: walkDeadlineNs,
                                visitedCount: &visitedCount
                            )
                            if !retryOutcome.candidates.isEmpty {
                                passOutcome = retryOutcome
                            } else {
                                if retryOutcome.isPartial {
                                    passOutcome.isPartial = true
                                }
                                if passOutcome.resolvedPrimaryWindowID == nil {
                                    passOutcome.resolvedPrimaryWindowID = retryOutcome.resolvedPrimaryWindowID
                                }
                                if passOutcome.resolvedPrimaryWindowTitle == nil {
                                    passOutcome.resolvedPrimaryWindowTitle = retryOutcome.resolvedPrimaryWindowTitle
                                }
                                if passOutcome.resolvedPrimaryWindowAXRectPt == nil {
                                    passOutcome.resolvedPrimaryWindowAXRectPt = retryOutcome.resolvedPrimaryWindowAXRectPt
                                }
                            }
                        }
                    }

                case .failure(let probeErr):
                    if probeErr == .ipcTimeout, clock.nowNanoseconds() >= walkDeadlineNs {
                        passOutcome.isPartial = true
                    }
                }
            }
        }

        let finalWindowID = passOutcome.resolvedPrimaryWindowID ?? fallbackWindow?.windowID
        let finalWindowTitle = passOutcome.resolvedPrimaryWindowTitle ?? fallbackWindow?.title

        let matchedCGWindowBounds: CGRect?
        if let finalWindowID, finalWindowID > 0 {
            matchedCGWindowBounds = appWindows
                .first(where: { $0.windowID == finalWindowID })
                .flatMap { Self.validPositiveRect($0.boundsQuartzPt) }
        } else {
            matchedCGWindowBounds = nil
        }

        let finalWindowBoundsQuartzPt = matchedCGWindowBounds
            ?? Self.validPositiveRect(passOutcome.resolvedPrimaryWindowAXRectPt)
            ?? fallbackWindowBoundsPt

        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: capturedAtTicks,
            frontmostPID: frontmostApp.pid,
            frontmostBundleID: frontmostApp.bundleID,
            frontmostAppName: frontmostApp.localizedName,
            windowID: finalWindowID,
            windowTitle: finalWindowTitle,
            isPartialSnapshot: passOutcome.isPartial,
            candidates: passOutcome.candidates,
            roiCrop: nil,
            windowBoundsQuartzPt: finalWindowBoundsQuartzPt
        )
    }

    private func runBoundedRootWalk(
        roots: AXBackendRootCollection<Backend.Handle>,
        appElement: Backend.Handle,
        frontmostApp: AXFrontmostApplicationDescriptor,
        appWindows: [AXOnScreenWindowDescriptor],
        epoch: UInt64,
        configuration: AXWalkConfiguration,
        walkDeadlineNs: UInt64,
        visitedCount: inout Int
    ) -> BoundedWalkPassOutcome {
        var seenHandles: Set<Backend.Handle> = [appElement]
        var queue = TwoLaneWalkQueue()

        func enqueueRoot(
            _ handle: Backend.Handle?,
            isPreferredWindow: Bool = false,
            highPriority: Bool = false
        ) {
            guard let handle, seenHandles.insert(handle).inserted else {
                return
            }
            queue.enqueue(
                WalkQueueItem(
                    handle: handle,
                    inheritedWindowID: 0,
                    parentRole: "AXApplication",
                    parentWasSelected: false,
                    isOverlaySubtree: highPriority,
                    isPreferredWindowRoot: isPreferredWindow
                ),
                highPriority: highPriority
            )
        }

        let hasExplicitPrimaryWindow = (roots.focusedWindow != nil || roots.mainWindow != nil)
        enqueueRoot(roots.focusedWindow, isPreferredWindow: true)
        enqueueRoot(roots.mainWindow, isPreferredWindow: roots.focusedWindow == nil)

        if !hasExplicitPrimaryWindow, let firstWindow = roots.windows.first {
            enqueueRoot(firstWindow, isPreferredWindow: true)
        }

        enqueueRoot(roots.menuBar)
        enqueueRoot(roots.extrasMenuBar)

        for windowHandle in roots.windows {
            enqueueRoot(windowHandle, isPreferredWindow: false)
        }

        for childHandle in roots.children {
            enqueueRoot(childHandle)
        }

        var isPartial = false
        var candidates: [CandidateElement] = []
        var resolvedPrimaryWindowID: UInt32?
        var resolvedPrimaryWindowTitle: String?
        var resolvedPrimaryWindowAXRectPt: CGRect?

        walkLoop: while let item = queue.popNext() {
            // Hard 80 ms total walk deadline checked before every node expansion (DESIGN.md §4.2).
            if clock.nowNanoseconds() >= walkDeadlineNs {
                isPartial = true
                break walkLoop
            }

            // Hard <= 600 visited-node cap.
            if visitedCount >= configuration.maxVisitedNodes {
                isPartial = true
                break walkLoop
            }

            visitedCount += 1

            let inspection = backend.inspectNode(
                item.handle,
                timeoutSeconds: configuration.perCallIPCTimeoutSeconds
            )

            let node: AXBackendInspectedNode<Backend.Handle>
            switch inspection {
            case .success(let inspected):
                node = inspected
            case .failure(let ipcError):
                if ipcError == .ipcTimeout {
                    isPartial = true
                } else if ipcError == .apiDisabled {
                    break walkLoop
                }
                continue walkLoop
            }

            let startsOverlay = Self.isOverlayContainer(role: node.role, subrole: node.subrole)
            let inOverlaySubtree = item.isOverlaySubtree || startsOverlay

            let effectiveWindowID = Self.resolveWindowID(
                node: node,
                startsOverlay: startsOverlay,
                inheritedWindowID: item.inheritedWindowID,
                appWindows: appWindows
            )

            if node.role == "AXWindow" {
                if resolvedPrimaryWindowID == nil || item.isPreferredWindowRoot {
                    if effectiveWindowID > 0 {
                        resolvedPrimaryWindowID = effectiveWindowID
                    }
                    if let validAXWindowRect = Self.validPositiveRect(node.screenRectPt) {
                        resolvedPrimaryWindowAXRectPt = validAXWindowRect
                    }
                    let matchedCGTitle = appWindows.first(where: { $0.windowID == effectiveWindowID })?.title
                    if let title = node.title ?? matchedCGTitle {
                        resolvedPrimaryWindowTitle = title
                    }
                }
            }

            if Self.shouldEmitCandidate(for: node),
               let rect = node.screenRectPt {
                let candidateID = "#e\(candidates.count + 1)"
                let candidate = CandidateElement(
                    id: candidateID,
                    snapshotEpoch: epoch,
                    pid: frontmostApp.pid,
                    bundleID: frontmostApp.bundleID,
                    windowID: effectiveWindowID,
                    role: node.role,
                    subrole: node.subrole,
                    title: node.title,
                    descriptionText: node.descriptionText ?? node.placeholderValue,
                    valuePreview: node.valuePreview,
                    enabled: node.enabled,
                    focused: node.focused,
                    screenRectPt: rect
                )
                candidates.append(candidate)
                registerEntry(
                    epoch: epoch,
                    candidateID: candidateID,
                    entry: RegisteredEntry(
                        handle: item.handle,
                        pid: frontmostApp.pid,
                        windowID: effectiveWindowID,
                        isOverlaySubtree: inOverlaySubtree
                    )
                )
            }

            if Self.shouldSkipClosedMenuBarSubmenu(node: node, parentItem: item) {
                continue
            }

            let opensActiveMenu = (node.role == "AXMenuBarItem" && node.selected)
            let childInOverlaySubtree = inOverlaySubtree || opensActiveMenu
            let prioritizeChild = childInOverlaySubtree
                || node.role == "AXMenuBar"
                || node.role == "AXMenuBarItem"

            let childHandles = Self.orderedChildren(for: node)
            for childHandle in childHandles where seenHandles.insert(childHandle).inserted {
                queue.enqueue(
                    WalkQueueItem(
                        handle: childHandle,
                        inheritedWindowID: effectiveWindowID,
                        parentRole: node.role,
                        parentWasSelected: node.selected,
                        isOverlaySubtree: childInOverlaySubtree,
                        isPreferredWindowRoot: false
                    ),
                    highPriority: prioritizeChild
                )
            }
        }

        return BoundedWalkPassOutcome(
            candidates: candidates,
            isPartial: isPartial,
            resolvedPrimaryWindowID: resolvedPrimaryWindowID,
            resolvedPrimaryWindowTitle: resolvedPrimaryWindowTitle,
            resolvedPrimaryWindowAXRectPt: resolvedPrimaryWindowAXRectPt
        )
    }

    // MARK: - Classification & Window Matching Helpers

    private static func validPositiveRect(_ rect: CGRect?) -> CGRect? {
        guard let rect,
              !rect.isNull,
              !rect.isInfinite,
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite,
              rect.size.width > 0,
              rect.size.height > 0 else {
            return nil
        }
        return rect
    }

    private static func isOverlayContainer(role: String, subrole: String?) -> Bool {
        if AXRoleClassification.overlayRoles.contains(role) {
            return true
        }
        if let subrole, AXRoleClassification.overlaySubroles.contains(subrole) {
            return true
        }
        return false
    }

    private static func shouldEmitCandidate(
        for node: AXBackendInspectedNode<Backend.Handle>
    ) -> Bool {
        if AXRoleClassification.nonCandidateStructuralRoles.contains(node.role) {
            return false
        }
        guard let rect = node.screenRectPt,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width >= 1.0, rect.size.height >= 1.0 else {
            return false
        }
        if AXRoleClassification.layoutWrapperRoles.contains(node.role) {
            let hasLabel = node.title != nil
                || node.descriptionText != nil
                || node.placeholderValue != nil
                || node.valuePreview != nil
            return hasLabel || node.focused
        }
        return true
    }

    private static func shouldSkipClosedMenuBarSubmenu(
        node: AXBackendInspectedNode<Backend.Handle>,
        parentItem: WalkQueueItem
    ) -> Bool {
        guard node.role == "AXMenu", parentItem.parentRole == "AXMenuBarItem" else {
            return false
        }
        let hasPositiveBounds = node.screenRectPt.map { $0.width > 0 && $0.height > 0 } ?? false
        return !parentItem.parentWasSelected && !hasPositiveBounds
    }

    private static func orderedChildren(
        for node: AXBackendInspectedNode<Backend.Handle>
    ) -> [Backend.Handle] {
        if AXRoleClassification.visibleChildrenPreferredRoles.contains(node.role),
           !node.visibleChildren.isEmpty {
            return node.visibleChildren
        }
        if node.visibleChildren.isEmpty {
            return node.children
        }
        if node.children.isEmpty {
            return node.visibleChildren
        }
        var combined = node.children
        combined.append(contentsOf: node.visibleChildren)
        return combined
    }

    private static func resolveWindowID(
        node: AXBackendInspectedNode<Backend.Handle>,
        startsOverlay: Bool,
        inheritedWindowID: UInt32,
        appWindows: [AXOnScreenWindowDescriptor]
    ) -> UInt32 {
        if let directWindowNumber = node.windowNumber, directWindowNumber > 0 {
            return directWindowNumber
        }

        if (node.role == "AXWindow" || startsOverlay),
           let rect = node.screenRectPt,
           rect.width > 0, rect.height > 0 {
            if let geometryMatch = matchOnScreenWindow(
                rect: rect,
                title: node.title,
                appWindows: appWindows
            ) {
                return geometryMatch.windowID
            }
        }

        if inheritedWindowID > 0 {
            return inheritedWindowID
        }

        return appWindows.first(where: { $0.layer == 0 })?.windowID
            ?? appWindows.first?.windowID
            ?? 0
    }

    private static func matchOnScreenWindow(
        rect: CGRect,
        title: String?,
        appWindows: [AXOnScreenWindowDescriptor]
    ) -> AXOnScreenWindowDescriptor? {
        guard !appWindows.isEmpty else { return nil }

        var bestMatch: AXOnScreenWindowDescriptor?
        var bestScore: CGFloat = .greatestFiniteMagnitude

        for candidate in appWindows {
            let bounds = candidate.boundsQuartzPt
            let edgeDelta = abs(bounds.minX - rect.minX)
                + abs(bounds.minY - rect.minY)
                + abs(bounds.maxX - rect.maxX)
                + abs(bounds.maxY - rect.maxY)

            if edgeDelta <= 32.0 {
                let titleBonus: CGFloat = (title != nil && candidate.title == title) ? -8.0 : 0.0
                let score = edgeDelta + titleBonus
                if score < bestScore {
                    bestScore = score
                    bestMatch = candidate
                }
            }
        }

        if let bestMatch {
            return bestMatch
        }

        if let title,
           let titleMatch = appWindows.first(where: { $0.title == title && $0.boundsQuartzPt.intersects(rect) }) {
            return titleMatch
        }

        return nil
    }
}
