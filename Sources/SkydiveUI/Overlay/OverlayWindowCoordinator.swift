import AppKit
import CoreGraphics
import Foundation
import SkydiveCore

/// Coordinates one eager `.statusBar`-level parent `SkydiveOverlayWindow` per display plus
/// one `24x24 pt` `SkydiveOverlayDismissPanel` child panel per active annotation.
///
/// INVARIANTS (`M2_PLAN.md` §1.1 #5, §2.2, §3.1, §3.7, §5.2, §7.1 #2):
/// - Eagerly allocates parent `SkydiveOverlayWindow`s at startup and registers their `CGWindowID`s in
///   `ExcludedWindowBox` before ordering on screen so `ScreenCaptureService` self-excludes from frame 1.
/// - Preserves sibling non-overlay `CGWindowID`s (`SkydiveHUDPanel`, `SkydiveSettingsWindow`, `OnboardingWindow`)
///   in `ExcludedWindowBox` and sibling fields in `OwnSurfaceBox`.
/// - Publishes active `24x24 pt` `overlayDismissRectsQuartzPt` in global top-left Quartz points.
/// - Never references the active-key-window screen API.
@MainActor
public final class OverlayWindowCoordinator: OverlayPresenting {
    public let ownSurfaceBox: OwnSurfaceBox?
    public let excludedWindowBox: ExcludedWindowBox

    public private(set) var activeAnnotations: [ResolvedAnnotationItem] = []
    public private(set) var speculativePreviewRing: SpeculativePreviewRing?
    public private(set) var parentWindowsByDisplayID: [UInt32: SkydiveOverlayWindow] = [:]
    public private(set) var dismissPanelsByAnnotationID: [String: SkydiveOverlayDismissPanel] = [:]
    public private(set) var currentAppearanceMode: AppearanceMode

    public var hasActiveOverlays: Bool {
        !activeAnnotations.isEmpty
    }

    public var onUserDismissedAnnotation: ((String, [ResolvedAnnotationItem]) -> Void)?
    public var onDismissRectsChanged: (([CGRect]) -> Void)?
    public var onOwnSurfaceChanged: ((OwnSurfaceSnapshot) -> Void)?
    public var onExcludedWindowIDsChanged: ((Set<UInt32>) -> Void)?

    private let displaysProvider: @MainActor () -> [DisplayGeometryDescriptor]
    private let primaryDisplayHeightProvider: @Sendable () -> CGFloat
    private let nowTicksProvider: @Sendable () -> UInt64
    private let orderWindowsFront: Bool
    private var managedExcludedWindowIDs: Set<UInt32> = []
    private var screenParametersObserver: NSObjectProtocol?

    public init(
        ownSurfaceBox: OwnSurfaceBox? = nil,
        excludedWindowBox: ExcludedWindowBox = ExcludedWindowBox(),
        appearanceMode: AppearanceMode = .dark,
        orderWindowsFront: Bool = true,
        eagerlyCreateParentPanels: Bool = true,
        observeScreenParameterChanges: Bool = false,
        displaysProvider: (@MainActor () -> [DisplayGeometryDescriptor])? = nil,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            QuartzScreenGeometry.mainDisplayHeightPt()
        },
        nowTicksProvider: @escaping @Sendable () -> UInt64 = {
            MonotonicTime.nowTicks()
        }
    ) {
        self.ownSurfaceBox = ownSurfaceBox
        self.excludedWindowBox = excludedWindowBox
        self.currentAppearanceMode = appearanceMode
        self.orderWindowsFront = orderWindowsFront
        self.displaysProvider = displaysProvider ?? {
            AnnotationGeometry.liveDisplayDescriptors()
        }
        self.primaryDisplayHeightProvider = primaryDisplayHeightProvider
        self.nowTicksProvider = nowTicksProvider

        if eagerlyCreateParentPanels {
            synchronizeDisplays()
        } else {
            syncOwnSurfaceDismissRects()
        }

        if observeScreenParameterChanges {
            startObservingScreenParameterChanges()
        }
    }

    public var overlayWindowIDs: Set<UInt32> {
        collectCurrentOverlayWindowIDs()
    }

    public var activeDismissRectsQuartzPt: [CGRect] {
        activeAnnotations.map(\.dismissRectQuartzPt)
    }

    public func parentWindow(forDisplayID displayID: UInt32) -> SkydiveOverlayWindow? {
        parentWindowsByDisplayID[displayID]
    }

    public func dismissPanel(forAnnotationID annotationID: String) -> SkydiveOverlayDismissPanel? {
        dismissPanelsByAnnotationID[annotationID]
    }

    public func startObservingScreenParameterChanges() {
        guard screenParametersObserver == nil else {
            return
        }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.synchronizeDisplays()
            }
        }
    }

    public func stopObservingScreenParameterChanges() {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
    }

    /// Reconciles per-display parent `SkydiveOverlayWindow` instances and syncs `ExcludedWindowBox`.
    public func synchronizeDisplays() {
        let descriptors = resolvedDisplayDescriptors()
        let theme = resolvedTheme(for: currentAppearanceMode)

        ensureParentWindowsSynchronized(for: descriptors, theme: theme)

        // Re-partition any active annotations across current parent windows & refresh child panel positions.
        if !activeAnnotations.isEmpty {
            let primaryHeight = primaryDisplayHeightProvider()
            let fallbackParent = descriptors.first.flatMap { parentWindowsByDisplayID[$0.displayID] }
            for (displayID, parent) in parentWindowsByDisplayID {
                let itemsForDisplay = activeAnnotations.filter { $0.displayID == displayID }
                parent.setAnnotations(itemsForDisplay, theme: theme)
            }
            for item in activeAnnotations {
                if let child = dismissPanelsByAnnotationID[item.id] {
                    child.applyTheme(theme)
                    child.updateDismissRect(item.dismissRectQuartzPt, primaryScreenHeightPt: primaryHeight)
                    let targetParent = parentWindowsByDisplayID[item.displayID] ?? fallbackParent
                    if let targetParent, child.parent !== targetParent {
                        child.parent?.removeChildWindow(child)
                        targetParent.addChildWindow(child, ordered: .above)
                    }
                }
            }
        }

        if let activeRing = speculativePreviewRing {
            if parentWindowsByDisplayID[activeRing.displayID] != nil {
                for (displayID, parent) in parentWindowsByDisplayID {
                    parent.setSpeculativePreview(
                        displayID == activeRing.displayID ? activeRing : nil,
                        theme: theme
                    )
                }
            } else {
                speculativePreviewRing = nil
                for parent in parentWindowsByDisplayID.values {
                    parent.setSpeculativePreview(nil, theme: theme)
                }
            }
        }

        syncExcludedWindowIDs()
        syncOwnSurfaceDismissRects()
    }

    private func ensureParentWindowsSynchronized(
        for descriptors: [DisplayGeometryDescriptor],
        theme: SkydiveTheme
    ) {
        let activeDisplayIDs = Set(descriptors.map(\.displayID))

        // Close parent windows for disconnected displays.
        let staleDisplayIDs = Set(parentWindowsByDisplayID.keys).subtracting(activeDisplayIDs)
        for staleID in staleDisplayIDs {
            if let staleWindow = parentWindowsByDisplayID.removeValue(forKey: staleID) {
                for child in staleWindow.childWindows ?? [] {
                    staleWindow.removeChildWindow(child)
                }
                staleWindow.orderOut(nil)
                staleWindow.close()
            }
        }

        // Update or eagerly create one parent overlay window per active display.
        for descriptor in descriptors {
            if let existing = parentWindowsByDisplayID[descriptor.displayID] {
                existing.updateDisplayDescriptor(descriptor)
                existing.applyTheme(theme)
                syncExcludedWindowIDs()
                if orderWindowsFront, !existing.isVisible {
                    existing.orderFrontRegardless()
                }
            } else {
                let created = SkydiveOverlayWindow(displayDescriptor: descriptor, theme: theme)
                parentWindowsByDisplayID[descriptor.displayID] = created
                // Register CGWindowID BEFORE ordering front so self-exclusion holds from frame 1.
                syncExcludedWindowIDs()
                if orderWindowsFront {
                    created.orderFrontRegardless()
                    syncExcludedWindowIDs()
                }
            }
        }
    }

    @discardableResult
    public func present(
        annotations: [AnnotationSpec],
        against snapshot: ObservationSnapshot,
        appearanceMode: AppearanceMode
    ) -> [ResolvedAnnotationItem] {
        self.currentAppearanceMode = appearanceMode
        synchronizeDisplays()

        detachAndCloseAllDismissPanels()

        let descriptors = resolvedDisplayDescriptors()
        let theme = resolvedTheme(for: appearanceMode)

        guard !annotations.isEmpty else {
            activeAnnotations = []
            for parent in parentWindowsByDisplayID.values {
                parent.setAnnotations([], theme: theme)
            }
            syncExcludedWindowIDs()
            syncOwnSurfaceDismissRects()
            return []
        }

        let reservedExplicitIDs = Set(
            annotations
                .map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        var seenAnnotationIDs = Set<String>()
        var uniqueAnnotations: [AnnotationSpec] = []
        uniqueAnnotations.reserveCapacity(annotations.count)
        var nextFallbackIndex = 1
        for rawSpec in annotations {
            let trimmedID = rawSpec.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let canonicalID: String
            if !trimmedID.isEmpty {
                canonicalID = trimmedID
            } else {
                while seenAnnotationIDs.contains("annotation-\(nextFallbackIndex)")
                    || reservedExplicitIDs.contains("annotation-\(nextFallbackIndex)") {
                    nextFallbackIndex += 1
                }
                canonicalID = "annotation-\(nextFallbackIndex)"
                nextFallbackIndex += 1
            }
            guard seenAnnotationIDs.insert(canonicalID).inserted else {
                continue
            }
            var normalizedSpec = rawSpec
            normalizedSpec.id = canonicalID
            uniqueAnnotations.append(normalizedSpec)
        }

        let resolvedItems = AnnotationGeometry.resolve(
            annotations: uniqueAnnotations,
            against: snapshot,
            displays: descriptors,
            theme: theme
        )
        self.activeAnnotations = resolvedItems

        for (displayID, parent) in parentWindowsByDisplayID {
            let itemsForDisplay = resolvedItems.filter { $0.displayID == displayID }
            parent.setAnnotations(itemsForDisplay, theme: theme)
            if orderWindowsFront, !parent.isVisible {
                parent.orderFrontRegardless()
            }
        }

        let primaryHeight = primaryDisplayHeightProvider()
        let fallbackParent = descriptors.first.flatMap { parentWindowsByDisplayID[$0.displayID] }

        // 1. Instantiate all 24x24 child dismiss panels (defer: false allocates CGWindowIDs immediately).
        var createdChildren: [(item: ResolvedAnnotationItem, panel: SkydiveOverlayDismissPanel)] = []
        createdChildren.reserveCapacity(resolvedItems.count)

        for item in resolvedItems {
            if let existingPanel = dismissPanelsByAnnotationID.removeValue(forKey: item.id) {
                existingPanel.onDismissClicked = nil
                existingPanel.parent?.removeChildWindow(existingPanel)
                existingPanel.orderOut(nil)
                existingPanel.close()
                createdChildren.removeAll { $0.item.id == item.id }
            }
            let childPanel = SkydiveOverlayDismissPanel(
                annotationID: item.id,
                dismissRectQuartzPt: item.dismissRectQuartzPt,
                primaryScreenHeightPt: primaryHeight,
                theme: theme
            )
            childPanel.onDismissClicked = { [weak self] clickedID in
                self?.handleUserDismissClick(id: clickedID)
            }
            dismissPanelsByAnnotationID[item.id] = childPanel
            createdChildren.append((item: item, panel: childPanel))
        }

        // 2. Register child CGWindowIDs in ExcludedWindowBox BEFORE attaching / ordering front.
        syncExcludedWindowIDs()

        // 3. Attach each child 24x24 panel to its display's .statusBar parent panel.
        for (item, childPanel) in createdChildren {
            if let parentWindow = parentWindowsByDisplayID[item.displayID] ?? fallbackParent {
                parentWindow.addChildWindow(childPanel, ordered: .above)
            }
            if orderWindowsFront {
                childPanel.orderFrontRegardless()
            }
        }

        syncExcludedWindowIDs()
        syncOwnSurfaceDismissRects()
        return resolvedItems
    }

    @discardableResult
    public func setSpeculativePreview(
        _ target: SpeculativePreviewTarget?,
        appearanceMode: AppearanceMode
    ) -> SpeculativePreviewRing? {
        self.currentAppearanceMode = appearanceMode
        let theme = resolvedTheme(for: appearanceMode)

        guard let target else {
            self.speculativePreviewRing = nil
            for parent in parentWindowsByDisplayID.values {
                parent.setSpeculativePreview(nil, theme: theme)
            }
            return nil
        }

        let descriptors = resolvedDisplayDescriptors()
        ensureParentWindowsSynchronized(for: descriptors, theme: theme)

        guard let resolvedRing = AnnotationGeometry.resolveSpeculativePreviewRing(
            target: target,
            displays: descriptors,
            renderedAtContinuousTicks: nowTicksProvider()
        ) else {
            self.speculativePreviewRing = nil
            for parent in parentWindowsByDisplayID.values {
                parent.setSpeculativePreview(nil, theme: theme)
            }
            syncExcludedWindowIDs()
            return nil
        }

        self.speculativePreviewRing = resolvedRing
        for (displayID, parent) in parentWindowsByDisplayID {
            if displayID == resolvedRing.displayID {
                parent.setSpeculativePreview(resolvedRing, theme: theme)
                if orderWindowsFront, !parent.isVisible {
                    parent.orderFrontRegardless()
                }
            } else {
                parent.setSpeculativePreview(nil, theme: theme)
            }
        }

        syncExcludedWindowIDs()
        return resolvedRing
    }

    public func dismissAnnotation(id: String) {
        removeAnnotation(id: id, notifyUserCallback: false)
    }

    public func clearAll() {
        detachAndCloseAllDismissPanels()
        activeAnnotations.removeAll()
        speculativePreviewRing = nil
        let theme = resolvedTheme(for: currentAppearanceMode)
        for parent in parentWindowsByDisplayID.values {
            parent.setAnnotations([], theme: theme)
            parent.setSpeculativePreview(nil, theme: theme)
        }
        syncExcludedWindowIDs()
        syncOwnSurfaceDismissRects()
    }

    /// Closes all child dismiss panels and all parent overlay windows on app shutdown,
    /// removing only overlay-managed `CGWindowID`s from `ExcludedWindowBox`.
    public func teardown() {
        stopObservingScreenParameterChanges()
        detachAndCloseAllDismissPanels()
        activeAnnotations.removeAll()
        speculativePreviewRing = nil

        for parent in parentWindowsByDisplayID.values {
            for child in parent.childWindows ?? [] {
                parent.removeChildWindow(child)
            }
            parent.setAnnotations([])
            parent.setSpeculativePreview(nil)
            parent.orderOut(nil)
            parent.close()
        }
        parentWindowsByDisplayID.removeAll()

        if !managedExcludedWindowIDs.isEmpty {
            excludedWindowBox.remove(managedExcludedWindowIDs)
            managedExcludedWindowIDs.removeAll()
        }
        onExcludedWindowIDsChanged?(Set())
        syncOwnSurfaceDismissRects()
    }

    // MARK: - Internal Lifecycle & Registry Synchronization

    private func handleUserDismissClick(id: String) {
        removeAnnotation(id: id, notifyUserCallback: true)
    }

    private func removeAnnotation(id: String, notifyUserCallback: Bool) {
        let matchedItems = activeAnnotations.filter { $0.id == id }
        guard !matchedItems.isEmpty else {
            return
        }
        activeAnnotations.removeAll { $0.id == id }

        if let childPanel = dismissPanelsByAnnotationID.removeValue(forKey: id) {
            childPanel.onDismissClicked = nil
            childPanel.parent?.removeChildWindow(childPanel)
            childPanel.orderOut(nil)
            childPanel.close()
        }

        for displayID in Set(matchedItems.map(\.displayID)) {
            if let parentWindow = parentWindowsByDisplayID[displayID] {
                let remainingOnDisplay = activeAnnotations.filter { $0.displayID == displayID }
                parentWindow.setAnnotations(remainingOnDisplay)
            }
        }

        syncExcludedWindowIDs()
        syncOwnSurfaceDismissRects()

        if notifyUserCallback {
            onUserDismissedAnnotation?(id, activeAnnotations)
        }
    }

    private func detachAndCloseAllDismissPanels() {
        for childPanel in dismissPanelsByAnnotationID.values {
            childPanel.onDismissClicked = nil
            childPanel.parent?.removeChildWindow(childPanel)
            childPanel.orderOut(nil)
            childPanel.close()
        }
        dismissPanelsByAnnotationID.removeAll()
    }

    private func resolvedDisplayDescriptors() -> [DisplayGeometryDescriptor] {
        let provided = displaysProvider().filter {
            !$0.quartzFramePt.isNull
                && !$0.quartzFramePt.isInfinite
                && $0.quartzFramePt.width > 0
                && $0.quartzFramePt.height > 0
        }
        return provided.isEmpty ? [AnnotationGeometry.fallbackPrimaryDisplayDescriptor()] : provided
    }

    private func resolvedTheme(for mode: AppearanceMode) -> SkydiveTheme {
        SkydiveTheme.resolveForAppAppearance(appearanceMode: mode)
    }

    private func collectCurrentOverlayWindowIDs() -> Set<UInt32> {
        var ids = Set<UInt32>()
        ids.reserveCapacity(parentWindowsByDisplayID.count + dismissPanelsByAnnotationID.count)
        for parent in parentWindowsByDisplayID.values {
            if let wid = parent.cgWindowID {
                ids.insert(wid)
            }
        }
        for child in dismissPanelsByAnnotationID.values {
            if let wid = child.cgWindowID {
                ids.insert(wid)
            }
        }
        return ids
    }

    private func syncExcludedWindowIDs() {
        let currentIDs = collectCurrentOverlayWindowIDs()
        let removedIDs = managedExcludedWindowIDs.subtracting(currentIDs)
        if !removedIDs.isEmpty {
            excludedWindowBox.remove(removedIDs)
        }
        if !currentIDs.isEmpty {
            excludedWindowBox.insert(currentIDs)
        }
        managedExcludedWindowIDs = currentIDs
        onExcludedWindowIDsChanged?(currentIDs)
    }

    private func syncOwnSurfaceDismissRects() {
        let rects = activeAnnotations.map(\.dismissRectQuartzPt)
        let snapshot: OwnSurfaceSnapshot
        if let ownSurfaceBox {
            ownSurfaceBox.update { current in
                current.overlayDismissRectsQuartzPt = rects
            }
            snapshot = ownSurfaceBox.read()
        } else {
            snapshot = OwnSurfaceSnapshot(overlayDismissRectsQuartzPt: rects)
        }
        onDismissRectsChanged?(rects)
        onOwnSurfaceChanged?(snapshot)
    }
}
