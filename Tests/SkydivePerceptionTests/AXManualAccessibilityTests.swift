import CoreGraphics
import Foundation
import SkydiveCore
import SkydivePerception
import XCTest
import os

// MARK: - Simulated Dormant Chromium & Live Window Guard Driver

private final class DormantChromiumClock: PerceptionClock, Sendable {
    private let nsLock: OSAllocatedUnfairLock<UInt64>

    init(initialNanoseconds: UInt64 = 1_000_000_000) {
        self.nsLock = OSAllocatedUnfairLock(initialState: initialNanoseconds)
    }

    func nowTicks() -> UInt64 {
        MonotonicTime.nanosecondsToTicks(nowNanoseconds())
    }

    func nowNanoseconds() -> UInt64 {
        nsLock.withLock { $0 }
    }

    func advance(nanoseconds deltaNs: UInt64) {
        nsLock.withLock { $0 &+= deltaNs }
    }
}

private final class DormantChromiumAXDriver: AXSnapshotTestDriving, Sendable {
    enum ManualProbeBehavior: Sendable {
        case wakesDormantChildren([String: AXSimulatedNodeSnapshot], childIDs: [String])
        case failsUnsupported(AXIPCError)
        case timesOutHung
    }

    struct State: Sendable {
        var selfPID: Int32 = 9000
        var frontmostApp = AXFrontmostApplicationDescriptor(
            pid: 4242,
            bundleID: "org.chromium.electron-fixture",
            localizedName: "ElectronFixture"
        )
        var windows: [AXOnScreenWindowDescriptor]
        var roots: AXSimulatedRootSnapshot
        var nodes: [String: AXSimulatedNodeSnapshot]
        var probeBehavior: ManualProbeBehavior
        var manualAccessibilityCalls: [(appNodeID: String, enabled: Bool, timeoutSeconds: Float)] = []
        var scopedLiveWindowQueries: [UInt32] = []
        var frontmostQueries: Int = 0
    }

    private let clock: DormantChromiumClock
    private let state: OSAllocatedUnfairLock<State>

    init(
        clock: DormantChromiumClock,
        windowBounds: CGRect = CGRect(x: 120, y: 90, width: 900, height: 640),
        initialNodes: [String: AXSimulatedNodeSnapshot],
        probeBehavior: ManualProbeBehavior
    ) {
        let winDesc = AXOnScreenWindowDescriptor(
            windowID: 401,
            ownerPID: 4242,
            layer: 0,
            boundsQuartzPt: windowBounds,
            title: "Electron Canvas"
        )
        self.clock = clock
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                windows: [winDesc],
                roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
                nodes: initialNodes,
                probeBehavior: probeBehavior
            )
        )
    }

    func mutate(_ block: @Sendable (inout State) -> Void) {
        state.withLock { block(&$0) }
    }

    func snapshot() -> State {
        state.withLock { $0 }
    }

    func resetGuardCounters() {
        state.withLock { mutable in
            mutable.scopedLiveWindowQueries.removeAll()
            mutable.frontmostQueries = 0
        }
    }

    // MARK: - AXSnapshotTestDriving

    func currentProcessID() -> Int32 {
        state.withLock { $0.selfPID }
    }

    func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor? {
        state.withLock { mutable in
            mutable.frontmostQueries += 1
            let app = mutable.frontmostApp
            return (excludePID == nil || app.pid != excludePID) ? app : nil
        }
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] {
        state.withLock { $0.windows }
    }

    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor] {
        state.withLock { mutable in
            mutable.scopedLiveWindowQueries.append(relativeToWindowID)
            let all = mutable.windows
            guard relativeToWindowID > 0 else {
                return all
            }
            guard let idx = all.firstIndex(where: { $0.windowID == relativeToWindowID }) else {
                return []
            }
            return Array(all[0...idx])
        }
    }

    func createApplicationElement(pid: Int32) -> String? {
        "app-\(pid)"
    }

    func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        .success(())
    }

    func copyRoots(appNodeID: String, pid: Int32, timeoutSeconds: Float) -> Result<AXSimulatedRootSnapshot, AXIPCError> {
        clock.advance(nanoseconds: 1_000_000)
        return .success(state.withLock { $0.roots })
    }

    func inspectNode(nodeID: String, timeoutSeconds: Float) -> Result<AXSimulatedNodeSnapshot, AXIPCError> {
        clock.advance(nanoseconds: 1_000_000)
        guard let node = state.withLock({ $0.nodes[nodeID] }) else {
            return .failure(.invalidElement)
        }
        return .success(node)
    }

    func copyLiveRectAndWindow(nodeID: String, timeoutSeconds: Float) -> Result<AXLiveRectAndWindow, AXIPCError> {
        guard let node = state.withLock({ $0.nodes[nodeID] }),
              let rect = node.screenRectPt else {
            return .failure(.invalidElement)
        }
        return .success(AXLiveRectAndWindow(screenRectPt: rect, windowNumber: node.windowNumber))
    }

    func setManualAccessibility(
        appNodeID: String,
        enabled: Bool,
        timeoutSeconds: Float
    ) -> Result<Void, AXIPCError> {
        let behavior = state.withLock { mutable -> ManualProbeBehavior in
            mutable.manualAccessibilityCalls.append(
                (appNodeID: appNodeID, enabled: enabled, timeoutSeconds: timeoutSeconds)
            )
            return mutable.probeBehavior
        }

        switch behavior {
        case .wakesDormantChildren(let awakenedNodes, let childIDs):
            clock.advance(nanoseconds: 3_000_000)
            state.withLock { mutable in
                for (id, spec) in awakenedNodes {
                    mutable.nodes[id] = spec
                }
                if var win = mutable.nodes["win-1"] {
                    win.children = childIDs
                    mutable.nodes["win-1"] = win
                }
            }
            return .success(())

        case .failsUnsupported(let err):
            clock.advance(nanoseconds: 1_000_000)
            return .failure(err)

        case .timesOutHung:
            let cappedNs = UInt64((Double(timeoutSeconds) * 1_000_000_000.0).rounded())
            clock.advance(nanoseconds: cappedNs)
            return .failure(.ipcTimeout)
        }
    }

    func performPress(nodeID: String, timeoutSeconds: Float) -> Bool { true }
    func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool { true }
    func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool { true }
}

// MARK: - AXManualAccessibilityTests

final class AXManualAccessibilityTests: XCTestCase {
    func testDormantChromiumTreeSetsAXManualAccessibilityAndFailsClosedOnUnsupportedError() async throws {
        let windowBounds = CGRect(x: 120, y: 90, width: 900, height: 640)
        let dormantWindowOnly: [String: AXSimulatedNodeSnapshot] = [
            "win-1": AXSimulatedNodeSnapshot(
                role: "AXWindow",
                title: "Electron Canvas",
                screenRectPt: windowBounds,
                windowNumber: 401,
                children: []
            )
        ]

        // 1. Dormant Chromium tree wakes upon `AXManualAccessibility = true` (<= 0.04 s timeout)
        //    and populates #e1..#e2 + windowBoundsQuartzPt within a single bounded 80 ms snapshot.
        let awakenedChildren: [String: AXSimulatedNodeSnapshot] = [
            "chromium-btn-1": AXSimulatedNodeSnapshot(
                role: "AXButton",
                title: "Run Query",
                screenRectPt: CGRect(x: 150, y: 140, width: 120, height: 32)
            ),
            "chromium-btn-2": AXSimulatedNodeSnapshot(
                role: "AXButton",
                title: "Export CSV",
                screenRectPt: CGRect(x: 290, y: 140, width: 120, height: 32)
            )
        ]
        let clockWake = DormantChromiumClock()
        let wakeDriver = DormantChromiumAXDriver(
            clock: clockWake,
            windowBounds: windowBounds,
            initialNodes: dormantWindowOnly,
            probeBehavior: .wakesDormantChildren(awakenedChildren, childIDs: ["chromium-btn-1", "chromium-btn-2"])
        )
        let wakeRegistry = AXElementRegistry(testDriver: wakeDriver, clock: clockWake)
        let wakeSnapshot = await AXSnapshotter(registry: wakeRegistry).captureSnapshot(epoch: 1)

        let wakeCalls = wakeDriver.snapshot().manualAccessibilityCalls
        XCTAssertEqual(wakeCalls.count, 1)
        XCTAssertEqual(wakeCalls[0].appNodeID, "app-4242")
        XCTAssertTrue(wakeCalls[0].enabled)
        XCTAssertLessThanOrEqual(wakeCalls[0].timeoutSeconds, 0.04 + 1e-6)
        XCTAssertEqual(wakeSnapshot.windowBoundsQuartzPt, windowBounds)
        XCTAssertEqual(wakeSnapshot.candidates.map(\.id), ["#e1", "#e2"])
        XCTAssertEqual(wakeSnapshot.candidates.compactMap(\.title), ["Run Query", "Export CSV"])

        // 2. Non-AX canvas / unsupported app (`kAXErrorAttributeUnsupported` -> `.failure(.failure)`)
        //    fails closed non-fatally with 0 candidates so VisionSupplementer + ROICropper take over automatically.
        let clockUnsupported = DormantChromiumClock()
        let unsupportedDriver = DormantChromiumAXDriver(
            clock: clockUnsupported,
            windowBounds: windowBounds,
            initialNodes: dormantWindowOnly,
            probeBehavior: .failsUnsupported(.failure)
        )
        let unsupportedRegistry = AXElementRegistry(testDriver: unsupportedDriver, clock: clockUnsupported)
        let unsupportedSnapshot = await AXSnapshotter(registry: unsupportedRegistry).captureSnapshot(epoch: 2)

        XCTAssertEqual(unsupportedDriver.snapshot().manualAccessibilityCalls.count, 1)
        XCTAssertFalse(unsupportedSnapshot.isPartialSnapshot)
        XCTAssertTrue(unsupportedSnapshot.candidates.isEmpty)
        XCTAssertEqual(unsupportedSnapshot.windowBoundsQuartzPt, windowBounds)
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: unsupportedSnapshot,
                userUtterance: "Export CSV",
                forceRegionInspection: false
            ).contains(.sparseOrPartialAX)
        )

        // Direct non-fatal helper on AXElementRegistry returns false cleanly on unsupported attribute.
        let directHelperUnsupported = await unsupportedRegistry.probeManualAccessibility(pid: 4242)
        XCTAssertFalse(directHelperUnsupported)

        // 3. Hung `AXManualAccessibility` IPC is bounded to `<= 0.04 s` (`40 ms`) and never stalls beyond walk deadline.
        let clockHung = DormantChromiumClock()
        let startNs = clockHung.nowNanoseconds()
        let hungDriver = DormantChromiumAXDriver(
            clock: clockHung,
            windowBounds: windowBounds,
            initialNodes: dormantWindowOnly,
            probeBehavior: .timesOutHung
        )
        let hungSnapshot = await AXSnapshotter(
            registry: AXElementRegistry(testDriver: hungDriver, clock: clockHung)
        ).captureSnapshot(epoch: 3)
        let elapsedHungNs = clockHung.nowNanoseconds() - startNs
        XCTAssertLessThanOrEqual(elapsedHungNs, 80_000_000)
        XCTAssertTrue(hungSnapshot.candidates.isEmpty)

        // 4. Normal app that already exposes >= 1 child control on initial walk skips AXManualAccessibility probe completely.
        var activeTree = dormantWindowOnly
        activeTree["win-1"]?.children = ["native-btn"]
        activeTree["native-btn"] = AXSimulatedNodeSnapshot(
            role: "AXButton",
            title: "OK",
            screenRectPt: CGRect(x: 200, y: 200, width: 80, height: 28)
        )
        let clockNative = DormantChromiumClock()
        let nativeDriver = DormantChromiumAXDriver(
            clock: clockNative,
            windowBounds: windowBounds,
            initialNodes: activeTree,
            probeBehavior: .failsUnsupported(.failure)
        )
        let nativeSnapshot = await AXSnapshotter(
            registry: AXElementRegistry(testDriver: nativeDriver, clock: clockNative)
        ).captureSnapshot(epoch: 4)
        XCTAssertEqual(nativeSnapshot.candidates.count, 1)
        XCTAssertEqual(nativeDriver.snapshot().manualAccessibilityCalls.count, 0)
    }

    func testLiveWindowStateVerifiesZOrderSkydiveSelfExclusionAndBoundsDriftUnderFiveMilliseconds() async {
        let clock = DormantChromiumClock()
        let initialBounds = CGRect(x: 120, y: 90, width: 900, height: 640)
        let driver = DormantChromiumAXDriver(
            clock: clock,
            windowBounds: initialBounds,
            initialNodes: [:],
            probeBehavior: .failsUnsupported(.failure)
        )

        // Place Skydive's own .statusBar overlay (801), 24x24 dismiss panel (811), and HUD (701) above window 401.
        let skydivePID: Int32 = 9000
        driver.mutate { state in
            state.windows = [
                AXOnScreenWindowDescriptor(
                    windowID: 701,
                    ownerPID: skydivePID,
                    layer: 26,
                    boundsQuartzPt: CGRect(x: 360, y: 24, width: 720, height: 148),
                    title: "Skydive HUD"
                ),
                AXOnScreenWindowDescriptor(
                    windowID: 811,
                    ownerPID: skydivePID,
                    layer: 25,
                    boundsQuartzPt: CGRect(x: 140, y: 110, width: 24, height: 24),
                    title: "Dismiss X"
                ),
                AXOnScreenWindowDescriptor(
                    windowID: 801,
                    ownerPID: skydivePID,
                    layer: 25,
                    boundsQuartzPt: CGRect(x: 0, y: 0, width: 1_512, height: 982),
                    title: "Skydive Overlay"
                ),
                AXOnScreenWindowDescriptor(
                    windowID: 401,
                    ownerPID: 4242,
                    layer: 0,
                    boundsQuartzPt: initialBounds,
                    title: "Electron Canvas"
                )
            ]
        }

        let registry = AXElementRegistry(testDriver: driver, clock: clock)
        // Dispatch through `any AXActionPerforming` existential as ActionExecutor does in SkydiveMotor.
        let existentialPerformer: any AXActionPerforming = registry

        driver.resetGuardCounters()
        let startNs = clock.nowNanoseconds()
        let frontmostState = await existentialPerformer.liveWindowState(windowID: 401, ownerPID: 4242)
        let elapsedNs = clock.nowNanoseconds() - startNs

        XCTAssertLessThan(elapsedNs, 5_000_000)
        XCTAssertEqual(
            frontmostState,
            AXLiveWindowState(
                windowID: 401,
                ownerPID: 4242,
                isFrontmostLayer: true,
                boundsQuartzPt: initialBounds
            )
        )
        XCTAssertEqual(driver.snapshot().scopedLiveWindowQueries, [401])
        XCTAssertEqual(driver.snapshot().frontmostQueries, 0)

        // Wrong ownerPID fails closed to nil.
        let wrongOwner = await existentialPerformer.liveWindowState(windowID: 401, ownerPID: 7777)
        XCTAssertNil(wrongOwner)

        // Window bounds drift (> 8.0 pt) is reported accurately for ActionExecutor's pre-fire drift guard.
        let driftedBounds = CGRect(x: 138, y: 104, width: 900, height: 640)
        driver.mutate { state in
            state.windows[3].boundsQuartzPt = driftedBounds
        }
        let driftedState = await existentialPerformer.liveWindowState(windowID: 401, ownerPID: 4242)
        XCTAssertEqual(driftedState?.isFrontmostLayer, true)
        XCTAssertEqual(driftedState?.boundsQuartzPt, driftedBounds)

        // Third-party overlapping window ahead of 401 marks `isFrontmostLayer == false`.
        driver.mutate { state in
            state.windows.insert(
                AXOnScreenWindowDescriptor(
                    windowID: 950,
                    ownerPID: 8888,
                    layer: 0,
                    boundsQuartzPt: CGRect(x: 200, y: 150, width: 400, height: 300),
                    title: "Intruder"
                ),
                at: 3
            )
        }
        let obscuredState = await existentialPerformer.liveWindowState(windowID: 401, ownerPID: 4242)
        XCTAssertEqual(obscuredState?.isFrontmostLayer, false)

        // Ordered-out / closed target window returns nil.
        driver.mutate { state in
            state.windows.removeAll { $0.windowID == 401 }
        }
        let vanishedState = await existentialPerformer.liveWindowState(windowID: 401, ownerPID: 4242)
        XCTAssertNil(vanishedState)
    }
}
