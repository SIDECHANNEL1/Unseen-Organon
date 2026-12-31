import AppKit
import CoreGraphics
import SkydiveCore
import SkydiveUI
import XCTest

final class SkydiveOverlayWindowTests: XCTestCase {
    @MainActor
    func testStatusBarLevelNonActivatingParentKeepsIgnoresMouseEventsPermanentlyTrue() {
        let descriptor = DisplayGeometryDescriptor(
            displayID: 101,
            appKitFramePt: CGRect(x: 0, y: 0, width: 1_440, height: 900),
            quartzFramePt: CGRect(x: 0, y: 0, width: 1_440, height: 900),
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )

        let overlayWindow = SkydiveOverlayWindow(displayDescriptor: descriptor, theme: .dark)
        defer { overlayWindow.close() }

        XCTAssertEqual(SkydiveOverlayWindow.overlayWindowLevel, .statusBar)
        XCTAssertEqual(overlayWindow.level, .statusBar)
        XCTAssertGreaterThan(
            SkydiveHUDPanel.hudWindowLevel.rawValue,
            SkydiveOverlayWindow.overlayWindowLevel.rawValue,
            "SkydiveHUDPanel (.statusBar + 1) must always order strictly above SkydiveOverlayWindow (.statusBar)"
        )

        XCTAssertTrue(overlayWindow.styleMask.contains(.borderless))
        XCTAssertTrue(overlayWindow.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(overlayWindow.canBecomeKey)
        XCTAssertFalse(overlayWindow.canBecomeMain)
        XCTAssertFalse(overlayWindow.isOpaque)
        XCTAssertFalse(overlayWindow.hasShadow)
        XCTAssertEqual(overlayWindow.backgroundColor.alphaComponent, 0.0, accuracy: 0.0001)
        XCTAssertTrue(
            overlayWindow.collectionBehavior.isSuperset(
                of: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            )
        )
        XCTAssertNotNil(overlayWindow.cgWindowID, "defer: false parent overlay panel must allocate a CGWindowID eagerly")
        XCTAssertTrue(overlayWindow.ignoresMouseEvents)

        // Attempting to flip ignoresMouseEvents to false MUST be rejected so parent canvas never steals clicks.
        overlayWindow.ignoresMouseEvents = false
        XCTAssertTrue(
            overlayWindow.ignoresMouseEvents,
            "Parent SkydiveOverlayWindow must keep ignoresMouseEvents == true permanently"
        )

        if let rootView = overlayWindow.contentView {
            XCTAssertFalse(containsBlurEffectView(in: rootView))
            XCTAssertNil(rootView.hitTest(NSPoint(x: 300, y: 300)))
            XCTAssertFalse(rootView.acceptsFirstResponder)
            XCTAssertFalse(rootView.needsPanelToBecomeKey)
        }
    }

    @MainActor
    func testChild24x24DismissPanelsAreMouseEnabledNonActivatingAndTrackedInOwnSurfaceAndExcludedBoxes() throws {
        let syntheticPrimaryHeightPt: CGFloat = 900.0
        let primaryQuartz = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let secondaryQuartz = CGRect(x: 1_440, y: 0, width: 1_280, height: 800)

        let displayA = DisplayGeometryDescriptor(
            displayID: 11,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: primaryQuartz,
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            ),
            quartzFramePt: primaryQuartz,
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )
        let displayB = DisplayGeometryDescriptor(
            displayID: 22,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: secondaryQuartz,
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            ),
            quartzFramePt: secondaryQuartz,
            backingScaleFactor: 1.0,
            pixelWidth: 1_280,
            pixelHeight: 800
        )

        let existingHUDRect = CGRect(x: 330, y: 16, width: 780, height: 156)
        let existingSettingsRect = CGRect(x: 120, y: 180, width: 760, height: 580)
        let ownSurfaceBox = OwnSurfaceBox(
            initialSnapshot: OwnSurfaceSnapshot(
                hudRectQuartzPt: existingHUDRect,
                settingsRectQuartzPt: existingSettingsRect,
                onboardingRectQuartzPt: nil,
                overlayDismissRectsQuartzPt: [],
                isComposerFocused: true
            )
        )
        let siblingHUDWindowID: UInt32 = 999_001
        let excludedWindowBox = ExcludedWindowBox(initialWindowIDs: [siblingHUDWindowID])

        let overlayCoordinator = OverlayWindowCoordinator(
            ownSurfaceBox: ownSurfaceBox,
            excludedWindowBox: excludedWindowBox,
            appearanceMode: .dark,
            orderWindowsFront: false,
            eagerlyCreateParentPanels: true,
            displaysProvider: { [displayA, displayB] },
            primaryDisplayHeightProvider: { syntheticPrimaryHeightPt }
        )
        defer { overlayCoordinator.teardown() }

        // 1. Eager startup parent panel creation (1 per display) + immediate CGWindowID registration.
        XCTAssertEqual(overlayCoordinator.parentWindowsByDisplayID.count, 2)
        let parentA = try XCTUnwrap(overlayCoordinator.parentWindow(forDisplayID: 11))
        let parentB = try XCTUnwrap(overlayCoordinator.parentWindow(forDisplayID: 22))
        let parentAID = try XCTUnwrap(parentA.cgWindowID)
        let parentBID = try XCTUnwrap(parentB.cgWindowID)
        XCTAssertNotEqual(parentAID, parentBID)
        XCTAssertEqual(overlayCoordinator.overlayWindowIDs, [parentAID, parentBID])
        XCTAssertEqual(excludedWindowBox.read(), [siblingHUDWindowID, parentAID, parentBID])
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt, [])
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)

        // 2. Present all 5 annotation shapes across both displays via `any OverlayPresenting` existential.
        let snapshot = ObservationSnapshot(
            epoch: 12,
            capturedAtContinuousTicks: 500,
            candidates: [
                CandidateElement(
                    id: "#e1",
                    snapshotEpoch: 12,
                    pid: 88,
                    windowID: 1,
                    role: "AXButton",
                    title: "見出し",
                    screenRectPt: CGRect(x: 160, y: 200, width: 140, height: 32)
                ),
                CandidateElement(
                    id: "#e2",
                    snapshotEpoch: 12,
                    pid: 88,
                    windowID: 1,
                    role: "AXStaticText",
                    title: "書式",
                    screenRectPt: CGRect(x: 420, y: 200, width: 100, height: 28)
                ),
                CandidateElement(
                    id: "#e3",
                    snapshotEpoch: 12,
                    pid: 88,
                    windowID: 1,
                    role: "AXGroup",
                    title: "メタデータ",
                    screenRectPt: CGRect(x: 700, y: 240, width: 180, height: 48)
                ),
                CandidateElement(
                    id: "#e4",
                    snapshotEpoch: 12,
                    pid: 88,
                    windowID: 2,
                    role: "AXColorWell",
                    title: "配色",
                    screenRectPt: CGRect(x: 1_640, y: 220, width: 120, height: 36) // Display B
                )
            ]
        )

        let specs: [AnnotationSpec] = [
            AnnotationSpec(id: "s-circle", shape: .circle, targetCandidateID: "#e1"),
            AnnotationSpec(id: "s-arrow", shape: .arrow, targetCandidateID: "#e2"),
            AnnotationSpec(id: "s-label", shape: .label, targetCandidateID: "#e2", text: "書式バッジ"),
            AnnotationSpec(id: "s-box", shape: .box, targetCandidateID: "#e3"),
            AnnotationSpec(
                id: "s-swatch",
                shape: .colorSwatch,
                targetCandidateID: "#e4",
                colorHex: "#38d9f5",
                backgroundHex: "#151f2b"
            )
        ]

        let presentingExistential: any OverlayPresenting = overlayCoordinator
        let resolved = presentingExistential.present(
            annotations: specs,
            against: snapshot,
            appearanceMode: .dark
        )
        XCTAssertEqual(resolved.count, 5)
        XCTAssertEqual(presentingExistential.activeAnnotations, resolved)
        XCTAssertEqual(overlayCoordinator.dismissPanelsByAnnotationID.count, 5)

        // Parent panels still have ignoresMouseEvents == true permanently.
        XCTAssertTrue(parentA.ignoresMouseEvents)
        XCTAssertTrue(parentB.ignoresMouseEvents)

        var childWindowIDs = Set<UInt32>()
        for item in resolved {
            let child = try XCTUnwrap(overlayCoordinator.dismissPanel(forAnnotationID: item.id))
            let expectedAppKitFrame = QuartzScreenGeometry.appKitRect(
                fromQuartz: item.dismissRectQuartzPt,
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            )
            XCTAssertEqual(child.frame.size, CGSize(width: 24, height: 24))
            XCTAssertEqual(child.frame, expectedAppKitFrame)
            XCTAssertEqual(child.frameQuartzPt(primaryScreenHeightPt: syntheticPrimaryHeightPt), item.dismissRectQuartzPt)
            XCTAssertEqual(child.level, .statusBar)
            XCTAssertTrue(child.styleMask.contains(.nonactivatingPanel))
            XCTAssertTrue(child.styleMask.contains(.borderless))
            XCTAssertFalse(child.canBecomeKey)
            XCTAssertFalse(child.canBecomeMain)
            XCTAssertFalse(child.ignoresMouseEvents)

            // Attempting to flip ignoresMouseEvents to true on a child 24x24 dismiss panel MUST keep it false.
            child.ignoresMouseEvents = true
            XCTAssertFalse(child.ignoresMouseEvents)

            XCTAssertTrue(child.buttonView.acceptsFirstMouse(for: nil))
            XCTAssertFalse(child.buttonView.acceptsFirstResponder)
            XCTAssertFalse(child.buttonView.needsPanelToBecomeKey)

            let expectedParent = (item.displayID == 11) ? parentA : parentB
            XCTAssertTrue(child.parent === expectedParent)
            XCTAssertTrue(expectedParent.childWindows?.contains(child) == true)

            let wid = try XCTUnwrap(child.cgWindowID)
            childWindowIDs.insert(wid)
        }
        XCTAssertEqual(childWindowIDs.count, 5)

        let expectedOverlayIDs = Set([parentAID, parentBID]).union(childWindowIDs)
        XCTAssertEqual(presentingExistential.overlayWindowIDs, expectedOverlayIDs)
        XCTAssertEqual(excludedWindowBox.read(), expectedOverlayIDs.union([siblingHUDWindowID]))

        // OwnSurfaceBox tracks all 5 disjoint 24x24 dismiss rects while preserving sibling HUD/Settings/focus state.
        let surfaceAfterPresent = ownSurfaceBox.read()
        XCTAssertEqual(surfaceAfterPresent.overlayDismissRectsQuartzPt, resolved.map(\.dismissRectQuartzPt))
        XCTAssertEqual(surfaceAfterPresent.hudRectQuartzPt, existingHUDRect)
        XCTAssertEqual(surfaceAfterPresent.settingsRectQuartzPt, existingSettingsRect)
        XCTAssertTrue(surfaceAfterPresent.isComposerFocused)

        // 3. clearAll() closes child 24x24 panels, keeps eager parent panels excluded, and preserves sibling HUD ID.
        presentingExistential.clearAll()
        XCTAssertTrue(presentingExistential.activeAnnotations.isEmpty)
        XCTAssertTrue(overlayCoordinator.dismissPanelsByAnnotationID.isEmpty)
        XCTAssertTrue((parentA.childWindows ?? []).isEmpty)
        XCTAssertTrue((parentB.childWindows ?? []).isEmpty)
        XCTAssertEqual(presentingExistential.overlayWindowIDs, [parentAID, parentBID])
        XCTAssertEqual(excludedWindowBox.read(), [siblingHUDWindowID, parentAID, parentBID])
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt, [])
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)

        // 4. teardown() removes managed parent overlay IDs while leaving sibling HUD ID intact.
        overlayCoordinator.teardown()
        XCTAssertEqual(excludedWindowBox.read(), [siblingHUDWindowID])
    }

    @MainActor
    func testDismissPanelClickHandlerRemovesSingleAnnotationWithoutActivatingApp() throws {
        let targetWindow = NSWindow(
            contentRect: NSRect(x: 160, y: 160, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        targetWindow.isReleasedWhenClosed = false
        defer { targetWindow.close() }

        let draftTextView = NSTextView(frame: NSRect(x: 12, y: 12, width: 456, height: 280))
        draftTextView.string = "下書きテスト"
        draftTextView.setSelectedRange(NSRange(location: 6, length: 0))
        targetWindow.contentView?.addSubview(draftTextView)
        _ = targetWindow.makeFirstResponder(draftTextView)
        targetWindow.makeKeyAndOrderFront(nil)
        let targetBecameKey = targetWindow.isKeyWindow

        let syntheticPrimaryHeightPt: CGFloat = 900.0
        let display = DisplayGeometryDescriptor(
            displayID: 1,
            appKitFramePt: CGRect(x: 0, y: 0, width: 1_440, height: 900),
            quartzFramePt: CGRect(x: 0, y: 0, width: 1_440, height: 900),
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )

        let ownSurfaceBox = OwnSurfaceBox(initialSnapshot: .empty)
        let excludedWindowBox = ExcludedWindowBox()
        let coordinator = OverlayWindowCoordinator(
            ownSurfaceBox: ownSurfaceBox,
            excludedWindowBox: excludedWindowBox,
            appearanceMode: .dark,
            orderWindowsFront: false,
            eagerlyCreateParentPanels: true,
            displaysProvider: { [display] },
            primaryDisplayHeightProvider: { syntheticPrimaryHeightPt }
        )
        defer { coordinator.teardown() }

        var userDismissEvents: [(id: String, remainingIDs: [String])] = []
        coordinator.onUserDismissedAnnotation = { dismissedID, remaining in
            userDismissEvents.append((id: dismissedID, remainingIDs: remaining.map(\.id)))
        }

        let snapshot = ObservationSnapshot(
            epoch: 20,
            capturedAtContinuousTicks: 900,
            candidates: [
                CandidateElement(
                    id: "#e1",
                    snapshotEpoch: 20,
                    pid: 55,
                    windowID: 4,
                    role: "AXButton",
                    title: "A",
                    screenRectPt: CGRect(x: 120, y: 180, width: 100, height: 32)
                ),
                CandidateElement(
                    id: "#e2",
                    snapshotEpoch: 20,
                    pid: 55,
                    windowID: 4,
                    role: "AXButton",
                    title: "B",
                    screenRectPt: CGRect(x: 340, y: 180, width: 100, height: 32)
                ),
                CandidateElement(
                    id: "#e3",
                    snapshotEpoch: 20,
                    pid: 55,
                    windowID: 4,
                    role: "AXButton",
                    title: "C",
                    screenRectPt: CGRect(x: 560, y: 180, width: 100, height: 32)
                )
            ]
        )

        let resolved = coordinator.present(
            annotations: [
                AnnotationSpec(id: "ann-1", shape: .circle, targetCandidateID: "#e1"),
                AnnotationSpec(id: "ann-2", shape: .arrow, targetCandidateID: "#e2"),
                AnnotationSpec(
                    id: "ann-3",
                    shape: .colorSwatch,
                    targetCandidateID: "#e3",
                    colorHex: "#38d9f5",
                    backgroundHex: "#151f2b"
                )
            ],
            against: snapshot,
            appearanceMode: .dark
        )
        XCTAssertEqual(resolved.map(\.id), ["ann-1", "ann-2", "ann-3"])
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt.count, 3)

        let middleDismissPanel = try XCTUnwrap(coordinator.dismissPanel(forAnnotationID: "ann-2"))
        let middleWindowID = try XCTUnwrap(middleDismissPanel.cgWindowID)
        XCTAssertTrue(excludedWindowBox.read().contains(middleWindowID))

        // Verify local hover state transitions on OverlayDismissButtonView.
        middleDismissPanel.buttonView.updateTrackingAreas()
        XCTAssertFalse(middleDismissPanel.isHovered)
        middleDismissPanel.buttonView.setHovered(true)
        XCTAssertTrue(middleDismissPanel.isHovered)
        middleDismissPanel.buttonView.setHovered(false)
        XCTAssertFalse(middleDismissPanel.isHovered)

        // Dispatch local leftMouseDown + leftMouseUp inside the 24x24 OverlayDismissButtonView.
        let clickPointInWindow = NSPoint(x: 12, y: 12)
        let mouseDown = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: clickPointInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: middleDismissPanel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            )
        )
        let mouseUp = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: clickPointInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: middleDismissPanel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 0.0
            )
        )

        middleDismissPanel.buttonView.mouseDown(with: mouseDown)
        middleDismissPanel.buttonView.mouseUp(with: mouseUp)

        // Assert ONLY ann-2 was removed, registries updated, and target keyWindow + draft text remained untouched.
        XCTAssertEqual(coordinator.activeAnnotations.map(\.id), ["ann-1", "ann-3"])
        XCTAssertNil(coordinator.dismissPanel(forAnnotationID: "ann-2"))
        XCTAssertNotNil(coordinator.dismissPanel(forAnnotationID: "ann-1"))
        XCTAssertNotNil(coordinator.dismissPanel(forAnnotationID: "ann-3"))
        XCTAssertEqual(userDismissEvents.count, 1)
        XCTAssertEqual(userDismissEvents.first?.id, "ann-2")
        XCTAssertEqual(userDismissEvents.first?.remainingIDs, ["ann-1", "ann-3"])

        XCTAssertFalse(excludedWindowBox.read().contains(middleWindowID))
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt.count, 2)
        XCTAssertEqual(
            ownSurfaceBox.read().overlayDismissRectsQuartzPt,
            coordinator.activeAnnotations.map(\.dismissRectQuartzPt)
        )

        for remainingPanel in coordinator.dismissPanelsByAnnotationID.values {
            XCTAssertFalse(remainingPanel.isKeyWindow)
        }
        for parentPanel in coordinator.parentWindowsByDisplayID.values {
            XCTAssertFalse(parentPanel.isKeyWindow)
        }
        if targetBecameKey {
            XCTAssertTrue(targetWindow.isKeyWindow)
        }
        XCTAssertTrue(targetWindow.firstResponder === draftTextView)
        XCTAssertEqual(draftTextView.string, "下書きテスト")
        XCTAssertEqual(draftTextView.selectedRange(), NSRange(location: 6, length: 0))
    }

    @MainActor
    func testR18A1DirectPresentWithDuplicateIDsAcrossDisplaysEnforcesUniqueChildPanelsAndCleanDismiss() throws {
        let syntheticPrimaryHeightPt: CGFloat = 900.0
        let primaryQuartz = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let secondaryQuartz = CGRect(x: 1_440, y: 0, width: 1_280, height: 800)

        let displayA = DisplayGeometryDescriptor(
            displayID: 11,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: primaryQuartz,
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            ),
            quartzFramePt: primaryQuartz,
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )
        let displayB = DisplayGeometryDescriptor(
            displayID: 22,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: secondaryQuartz,
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            ),
            quartzFramePt: secondaryQuartz,
            backingScaleFactor: 1.0,
            pixelWidth: 1_280,
            pixelHeight: 800
        )

        let existingHUDRect = CGRect(x: 330, y: 16, width: 780, height: 156)
        let ownSurfaceBox = OwnSurfaceBox(
            initialSnapshot: OwnSurfaceSnapshot(
                hudRectQuartzPt: existingHUDRect,
                settingsRectQuartzPt: nil,
                onboardingRectQuartzPt: nil,
                overlayDismissRectsQuartzPt: [],
                isComposerFocused: false
            )
        )
        let siblingHUDWindowID: UInt32 = 999_002
        let excludedWindowBox = ExcludedWindowBox(initialWindowIDs: [siblingHUDWindowID])

        let overlayCoordinator = OverlayWindowCoordinator(
            ownSurfaceBox: ownSurfaceBox,
            excludedWindowBox: excludedWindowBox,
            appearanceMode: .dark,
            orderWindowsFront: false,
            eagerlyCreateParentPanels: true,
            displaysProvider: { [displayA, displayB] },
            primaryDisplayHeightProvider: { syntheticPrimaryHeightPt }
        )
        defer { overlayCoordinator.teardown() }

        let parentA = try XCTUnwrap(overlayCoordinator.parentWindow(forDisplayID: 11))
        let parentB = try XCTUnwrap(overlayCoordinator.parentWindow(forDisplayID: 22))
        let parentAID = try XCTUnwrap(parentA.cgWindowID)
        let parentBID = try XCTUnwrap(parentB.cgWindowID)

        let snapshot = ObservationSnapshot(
            epoch: 30,
            capturedAtContinuousTicks: 1_200,
            candidates: [
                CandidateElement(
                    id: "#e1",
                    snapshotEpoch: 30,
                    pid: 88,
                    windowID: 1,
                    role: "AXButton",
                    title: "A1",
                    screenRectPt: CGRect(x: 160, y: 200, width: 120, height: 32)
                ),
                CandidateElement(
                    id: "#e2",
                    snapshotEpoch: 30,
                    pid: 88,
                    windowID: 1,
                    role: "AXButton",
                    title: "A2",
                    screenRectPt: CGRect(x: 380, y: 200, width: 120, height: 32)
                ),
                CandidateElement(
                    id: "#e3",
                    snapshotEpoch: 30,
                    pid: 88,
                    windowID: 1,
                    role: "AXButton",
                    title: "A3",
                    screenRectPt: CGRect(x: 600, y: 200, width: 120, height: 32)
                ),
                CandidateElement(
                    id: "#e4",
                    snapshotEpoch: 30,
                    pid: 88,
                    windowID: 2,
                    role: "AXButton",
                    title: "B1",
                    screenRectPt: CGRect(x: 1_560, y: 220, width: 120, height: 32)
                ),
                CandidateElement(
                    id: "#e5",
                    snapshotEpoch: 30,
                    pid: 88,
                    windowID: 2,
                    role: "AXButton",
                    title: "B2",
                    screenRectPt: CGRect(x: 1_780, y: 220, width: 120, height: 32)
                )
            ]
        )

        let resolved = overlayCoordinator.present(
            annotations: [
                AnnotationSpec(id: "dup-1", shape: .circle, targetCandidateID: "#e1"),
                AnnotationSpec(id: " dup-1 ", shape: .box, targetCandidateID: "#e4"),
                AnnotationSpec(id: "unique-2", shape: .arrow, targetCandidateID: "#e5"),
                AnnotationSpec(id: "   ", shape: .label, targetCandidateID: "#e2", text: "Empty"),
                AnnotationSpec(id: "annotation-1", shape: .box, targetCandidateID: "#e3")
            ],
            against: snapshot,
            appearanceMode: .dark
        )

        XCTAssertEqual(resolved.map(\.id), ["dup-1", "unique-2", "annotation-2", "annotation-1"])
        XCTAssertEqual(overlayCoordinator.activeAnnotations.map(\.id), ["dup-1", "unique-2", "annotation-2", "annotation-1"])
        XCTAssertEqual(overlayCoordinator.dismissPanelsByAnnotationID.count, 4)
        XCTAssertEqual((parentA.childWindows ?? []).count, 3)
        XCTAssertEqual((parentB.childWindows ?? []).count, 1)

        var childWindowIDs = Set<UInt32>()
        for item in resolved {
            let panel = try XCTUnwrap(overlayCoordinator.dismissPanel(forAnnotationID: item.id))
            let expectedParent = (item.displayID == 11) ? parentA : parentB
            XCTAssertTrue(panel.parent === expectedParent)
            XCTAssertTrue(expectedParent.childWindows?.contains(panel) == true)
            let wid = try XCTUnwrap(panel.cgWindowID)
            childWindowIDs.insert(wid)
        }
        XCTAssertEqual(childWindowIDs.count, 4)

        let expectedOverlayIDs = Set([parentAID, parentBID]).union(childWindowIDs)
        XCTAssertEqual(overlayCoordinator.overlayWindowIDs, expectedOverlayIDs)
        XCTAssertEqual(excludedWindowBox.read(), expectedOverlayIDs.union([siblingHUDWindowID]))
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt, resolved.map(\.dismissRectQuartzPt))
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)

        // Dismiss first annotation on Display A: Display B keeps unique-2 untouched.
        let dup1PanelID = try XCTUnwrap(overlayCoordinator.dismissPanel(forAnnotationID: "dup-1")?.cgWindowID)
        overlayCoordinator.dismissAnnotation(id: "dup-1")
        XCTAssertNil(overlayCoordinator.dismissPanel(forAnnotationID: "dup-1"))
        XCTAssertEqual(overlayCoordinator.activeAnnotations.map(\.id), ["unique-2", "annotation-2", "annotation-1"])
        XCTAssertEqual((parentA.childWindows ?? []).count, 2)
        XCTAssertEqual((parentB.childWindows ?? []).count, 1)
        XCTAssertFalse(excludedWindowBox.read().contains(dup1PanelID))
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt.count, 3)

        // Dismiss remaining annotations across both displays: zero orphan child windows remain.
        overlayCoordinator.dismissAnnotation(id: "unique-2")
        overlayCoordinator.dismissAnnotation(id: "annotation-2")
        overlayCoordinator.dismissAnnotation(id: "annotation-1")

        XCTAssertTrue(overlayCoordinator.activeAnnotations.isEmpty)
        XCTAssertTrue(overlayCoordinator.dismissPanelsByAnnotationID.isEmpty)
        XCTAssertTrue((parentA.childWindows ?? []).isEmpty)
        XCTAssertTrue((parentB.childWindows ?? []).isEmpty)
        XCTAssertEqual(overlayCoordinator.overlayWindowIDs, [parentAID, parentBID])
        XCTAssertEqual(excludedWindowBox.read(), [siblingHUDWindowID, parentAID, parentBID])
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt, [])
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)
    }

    @MainActor
    private func containsBlurEffectView(in view: NSView) -> Bool {
        let typeName = String(describing: type(of: view))
        if typeName.contains("VisualEffect") {
            return true
        }
        return view.subviews.contains { containsBlurEffectView(in: $0) }
    }
}
