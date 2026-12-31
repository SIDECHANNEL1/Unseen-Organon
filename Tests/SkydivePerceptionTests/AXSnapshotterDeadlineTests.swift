import CoreGraphics
import Foundation
import SkydiveCore
import SkydivePerception
import XCTest
import os

// MARK: - Deterministic Simulated Clock & AX Test Driver

private final class SimulatedPerceptionClock: PerceptionClock, Sendable {
    private let nanosecondsStorage: OSAllocatedUnfairLock<UInt64>

    init(initialNanoseconds: UInt64 = 1_000_000_000) {
        self.nanosecondsStorage = OSAllocatedUnfairLock(initialState: initialNanoseconds)
    }

    func nowTicks() -> UInt64 {
        MonotonicTime.nanosecondsToTicks(nowNanoseconds())
    }

    func nowNanoseconds() -> UInt64 {
        nanosecondsStorage.withLock { $0 }
    }

    func advance(nanoseconds deltaNs: UInt64) {
        nanosecondsStorage.withLock { current in
            current &+= deltaNs
        }
    }
}

private struct SimulatedNodeSpec: Sendable {
    var snapshot: AXSimulatedNodeSnapshot
    var simulatedLatencyNs: UInt64 = 0
    var forcedError: AXIPCError? = nil
    var supportsPress: Bool = true
    var isValueSettable: Bool = true
}

private final class SimulatedAXDriver: AXSnapshotTestDriving, Sendable {
    struct MutableState: Sendable {
        var selfPID: Int32
        var frontmostApp: AXFrontmostApplicationDescriptor?
        var windows: [AXOnScreenWindowDescriptor]
        var roots: AXSimulatedRootSnapshot
        var rootCopyLatencyNs: UInt64 = 0
        var nodes: [String: SimulatedNodeSpec]
        var recordedTimeoutsByNode: [String: Float] = [:]
        var recordedPressTimeoutsByNode: [String: Float] = [:]
        var inspectedNodeOrder: [String] = []
        var pressedNodeIDs: [String] = []
        var writtenValuesByNode: [String: String] = [:]
        var focusedStatesByNode: [String: Bool] = [:]
        var frontmostQueryCount: Int = 0
        var fullWindowListQueryCount: Int = 0
        var activeDisplayBoundsQueryCount: Int = 0
        var scopedLiveWindowQueryWindowIDs: [UInt32] = []
        var liveRectKnownWindowIDs: [UInt32] = []
    }

    private let clock: SimulatedPerceptionClock
    private let state: OSAllocatedUnfairLock<MutableState>

    init(
        clock: SimulatedPerceptionClock,
        selfPID: Int32 = 9000,
        frontmostApp: AXFrontmostApplicationDescriptor? = AXFrontmostApplicationDescriptor(
            pid: 4242,
            bundleID: "app.skydive.gridfixture",
            localizedName: "SkydiveGridFixture"
        ),
        windows: [AXOnScreenWindowDescriptor] = [
            AXOnScreenWindowDescriptor(
                windowID: 101,
                ownerPID: 4242,
                layer: 0,
                boundsQuartzPt: CGRect(x: 100, y: 100, width: 800, height: 600),
                title: "Grid Fixture"
            )
        ],
        roots: AXSimulatedRootSnapshot,
        nodes: [String: SimulatedNodeSpec]
    ) {
        self.clock = clock
        self.state = OSAllocatedUnfairLock(
            initialState: MutableState(
                selfPID: selfPID,
                frontmostApp: frontmostApp,
                windows: windows,
                roots: roots,
                nodes: nodes
            )
        )
    }

    func mutate(_ block: @Sendable (inout MutableState) -> Void) {
        state.withLock { mutable in
            block(&mutable)
        }
    }

    func inspectedNodeOrder() -> [String] {
        state.withLock { $0.inspectedNodeOrder }
    }

    func recordedTimeouts() -> [String: Float] {
        state.withLock { $0.recordedTimeoutsByNode }
    }

    func recordedPressTimeouts() -> [String: Float] {
        state.withLock { $0.recordedPressTimeoutsByNode }
    }

    func pressedNodeIDs() -> [String] {
        state.withLock { $0.pressedNodeIDs }
    }

    func writtenValues() -> [String: String] {
        state.withLock { $0.writtenValuesByNode }
    }

    func focusedStates() -> [String: Bool] {
        state.withLock { $0.focusedStatesByNode }
    }

    func resetQueryCounters() {
        state.withLock { mutable in
            mutable.frontmostQueryCount = 0
            mutable.fullWindowListQueryCount = 0
            mutable.activeDisplayBoundsQueryCount = 0
            mutable.scopedLiveWindowQueryWindowIDs.removeAll()
            mutable.liveRectKnownWindowIDs.removeAll()
        }
    }

    func activeDisplayBoundsQueryCount() -> Int {
        state.withLock { $0.activeDisplayBoundsQueryCount }
    }

    func queryCounters() -> (
        frontmost: Int,
        fullWindows: Int,
        scopedWindowIDs: [UInt32],
        knownWindowIDs: [UInt32]
    ) {
        state.withLock { current in
            (
                current.frontmostQueryCount,
                current.fullWindowListQueryCount,
                current.scopedLiveWindowQueryWindowIDs,
                current.liveRectKnownWindowIDs
            )
        }
    }

    // MARK: - AXSnapshotTestDriving

    func currentProcessID() -> Int32 {
        state.withLock { $0.selfPID }
    }

    func activeDisplayBoundsQuartzPt() -> [CGRect] {
        state.withLock { current in
            current.activeDisplayBoundsQueryCount += 1
        }
        return [
            CGRect(x: 0, y: 0, width: 3_840, height: 2_160),
            CGRect(x: 0, y: 0, width: 1_512, height: 982),
            CGRect(x: 0, y: 0, width: 1_440, height: 900)
        ]
    }

    func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor? {
        state.withLock { current in
            current.frontmostQueryCount += 1
            if let app = current.frontmostApp {
                if excludePID == nil || app.pid != excludePID {
                    return app
                }
            }
            return nil
        }
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] {
        state.withLock { current in
            current.fullWindowListQueryCount += 1
            return current.windows
        }
    }

    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor] {
        state.withLock { current in
            current.scopedLiveWindowQueryWindowIDs.append(relativeToWindowID)
            let allWindows = current.windows
            guard relativeToWindowID > 0 else {
                return allWindows
            }
            guard let targetIndex = allWindows.firstIndex(where: { $0.windowID == relativeToWindowID }) else {
                return []
            }
            return Array(allWindows[0...targetIndex])
        }
    }

    func createApplicationElement(pid: Int32) -> String? {
        "app-\(pid)"
    }

    func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        state.withLock { current in
            current.recordedTimeoutsByNode[nodeID] = timeoutSeconds
        }
        return .success(())
    }

    func copyRoots(
        appNodeID: String,
        pid: Int32,
        timeoutSeconds: Float
    ) -> Result<AXSimulatedRootSnapshot, AXIPCError> {
        let timeoutNs = Self.timeoutNanoseconds(timeoutSeconds)
        let (roots, latencyNs) = state.withLock { current -> (AXSimulatedRootSnapshot, UInt64) in
            current.recordedTimeoutsByNode[appNodeID] = timeoutSeconds
            return (current.roots, current.rootCopyLatencyNs)
        }
        if latencyNs > timeoutNs {
            clock.advance(nanoseconds: timeoutNs)
            return .failure(.ipcTimeout)
        }
        clock.advance(nanoseconds: latencyNs)
        return .success(roots)
    }

    func inspectNode(
        nodeID: String,
        timeoutSeconds: Float
    ) -> Result<AXSimulatedNodeSnapshot, AXIPCError> {
        let timeoutNs = Self.timeoutNanoseconds(timeoutSeconds)
        let maybeSpec = state.withLock { current -> SimulatedNodeSpec? in
            current.recordedTimeoutsByNode[nodeID] = timeoutSeconds
            current.inspectedNodeOrder.append(nodeID)
            return current.nodes[nodeID]
        }

        guard let spec = maybeSpec else {
            return .failure(.invalidElement)
        }

        if spec.simulatedLatencyNs > timeoutNs {
            // Simulates AXUIElementSetMessagingTimeout cutting off the hung Mach RPC at timeoutSeconds.
            clock.advance(nanoseconds: timeoutNs)
            return .failure(.ipcTimeout)
        }

        clock.advance(nanoseconds: spec.simulatedLatencyNs)

        if let forcedError = spec.forcedError {
            return .failure(forcedError)
        }

        return .success(spec.snapshot)
    }

    func copyLiveRectAndWindow(
        nodeID: String,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError> {
        let timeoutNs = Self.timeoutNanoseconds(timeoutSeconds)
        let maybeSpec = state.withLock { current -> SimulatedNodeSpec? in
            current.recordedTimeoutsByNode["live:\(nodeID)"] = timeoutSeconds
            return current.nodes[nodeID]
        }

        guard let spec = maybeSpec else {
            return .failure(.invalidElement)
        }

        if spec.simulatedLatencyNs > timeoutNs {
            clock.advance(nanoseconds: timeoutNs)
            return .failure(.ipcTimeout)
        }

        clock.advance(nanoseconds: spec.simulatedLatencyNs)

        if let forcedError = spec.forcedError {
            return .failure(forcedError)
        }

        guard let rect = spec.snapshot.screenRectPt else {
            return .failure(.invalidElement)
        }

        return .success(
            AXLiveRectAndWindow(
                screenRectPt: rect,
                windowNumber: spec.snapshot.windowNumber
            )
        )
    }

    func copyLiveRectAndWindow(
        nodeID: String,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError> {
        state.withLock { current in
            current.liveRectKnownWindowIDs.append(knownWindowID)
        }
        return copyLiveRectAndWindow(nodeID: nodeID, timeoutSeconds: timeoutSeconds)
    }

    func performPress(nodeID: String, timeoutSeconds: Float) -> Bool {
        state.withLock { current in
            current.recordedPressTimeoutsByNode[nodeID] = timeoutSeconds
            guard let spec = current.nodes[nodeID], spec.supportsPress else {
                return false
            }
            current.pressedNodeIDs.append(nodeID)
            return true
        }
    }

    func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool {
        state.withLock { current in
            guard var spec = current.nodes[nodeID], spec.isValueSettable else {
                return false
            }
            spec.snapshot.valuePreview = text
            current.nodes[nodeID] = spec
            current.writtenValuesByNode[nodeID] = text
            return true
        }
    }

    func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool {
        state.withLock { current in
            guard var spec = current.nodes[nodeID] else {
                return false
            }
            spec.snapshot.focused = focused
            current.nodes[nodeID] = spec
            current.focusedStatesByNode[nodeID] = focused
            return true
        }
    }

    private static func timeoutNanoseconds(_ seconds: Float) -> UInt64 {
        guard seconds > 0 else { return 0 }
        let microseconds = (Double(seconds) * 1_000_000.0).rounded()
        return UInt64(microseconds) * 1_000
    }
}

// MARK: - AXSnapshotter & AXElementRegistry Offline Deterministic Tests

final class AXSnapshotterDeadlineTests: XCTestCase {
    func testTotalWalkDeadline80msCutsWalkShortAndFlagsPartialSnapshot() async {
        let clock = SimulatedPerceptionClock()
        let buttonIDs = (1...12).map { "btn-\($0)" }

        var nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Grid Fixture",
                    screenRectPt: CGRect(x: 100, y: 100, width: 800, height: 600),
                    windowNumber: 101,
                    children: buttonIDs
                ),
                simulatedLatencyNs: 16_000_000 // 16 ms
            )
        ]

        for index in 1...12 {
            nodes["btn-\(index)"] = SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Step \(index)",
                    screenRectPt: CGRect(x: 120, y: CGFloat(120 + index * 36), width: 140, height: 28)
                ),
                simulatedLatencyNs: 16_000_000 // 16 ms per IPC call (< 40 ms cap)
            )
        }

        let driver = SimulatedAXDriver(
            clock: clock,
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )
        let registry = AXElementRegistry(testDriver: driver, clock: clock)
        let snapshotter = AXSnapshotter(registry: registry)

        let startNs = clock.nowNanoseconds()
        let snapshot = await snapshotter.captureSnapshot(epoch: 1)
        let elapsedNs = clock.nowNanoseconds() - startNs

        // win-1 (16ms) + btn-1 (32ms) + btn-2 (48ms) + btn-3 (64ms) + btn-4 (80ms) -> deadline reached before btn-5.
        XCTAssertTrue(snapshot.isPartialSnapshot)
        XCTAssertEqual(elapsedNs, 80_000_000)
        XCTAssertEqual(snapshot.candidates.count, 4)
        XCTAssertEqual(snapshot.candidates.map(\.id), ["#e1", "#e2", "#e3", "#e4"])
        XCTAssertEqual(snapshot.candidates.compactMap(\.title), ["Step 1", "Step 2", "Step 3", "Step 4"])
        XCTAssertEqual(driver.inspectedNodeOrder(), ["win-1", "btn-1", "btn-2", "btn-3", "btn-4"])

        let registeredIDs = await registry.registeredCandidateIDs(forEpoch: 1)
        XCTAssertEqual(registeredIDs, Set(["#e1", "#e2", "#e3", "#e4"]))
    }

    func testPerCall40msIPCTimeoutCapsHungNodeAndCollectsHealthySiblings() async {
        let clock = SimulatedPerceptionClock()

        let nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Target App",
                    screenRectPt: CGRect(x: 80, y: 80, width: 900, height: 700),
                    windowNumber: 101,
                    children: ["btn-before", "hung-group", "btn-after-1", "btn-after-2"]
                ),
                simulatedLatencyNs: 2_000_000 // 2 ms
            ),
            "btn-before": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Before",
                    screenRectPt: CGRect(x: 100, y: 120, width: 100, height: 30)
                ),
                simulatedLatencyNs: 2_000_000
            ),
            "hung-group": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXGroup",
                    screenRectPt: CGRect(x: 100, y: 170, width: 300, height: 200),
                    children: ["unreachable-child"]
                ),
                simulatedLatencyNs: 250_000_000 // Hung 250 ms (> 40 ms per-call IPC cap)
            ),
            "unreachable-child": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Unreachable",
                    screenRectPt: CGRect(x: 110, y: 180, width: 100, height: 30)
                ),
                simulatedLatencyNs: 1_000_000
            ),
            "btn-after-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "After 1",
                    screenRectPt: CGRect(x: 100, y: 400, width: 100, height: 30)
                ),
                simulatedLatencyNs: 2_000_000
            ),
            "btn-after-2": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "After 2",
                    screenRectPt: CGRect(x: 220, y: 400, width: 100, height: 30)
                ),
                simulatedLatencyNs: 2_000_000
            )
        ]

        let driver = SimulatedAXDriver(
            clock: clock,
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )
        let registry = AXElementRegistry(testDriver: driver, clock: clock)
        let snapshotter = AXSnapshotter(registry: registry)

        let startNs = clock.nowNanoseconds()
        let snapshot = await snapshotter.captureSnapshot(epoch: 2)
        let elapsedNs = clock.nowNanoseconds() - startNs

        // Verify exact 0.04 s (40 ms) per-call timeout was passed to the backend.
        let timeouts = driver.recordedTimeouts()
        XCTAssertEqual(timeouts["app-4242"] ?? 0, 0.04, accuracy: 0.0001)
        XCTAssertEqual(timeouts["hung-group"] ?? 0, 0.04, accuracy: 0.0001)

        // Hung node capped at 40 ms + 4 healthy nodes * 2 ms = 48 ms total (< 80 ms).
        XCTAssertEqual(elapsedNs, 48_000_000)
        XCTAssertTrue(snapshot.isPartialSnapshot)
        XCTAssertEqual(snapshot.candidates.compactMap(\.title), ["Before", "After 1", "After 2"])
        XCTAssertFalse(driver.inspectedNodeOrder().contains("unreachable-child"))
    }

    func testNodeCap600HaltsWalkAndSetsPartialOnlyWhenUnvisitedNodesRemain() async {
        // Case A: 750 buttons + 1 window = 751 nodes -> cut short at 600 visited nodes (isPartialSnapshot == true).
        let clockA = SimulatedPerceptionClock()
        let manyButtonIDs = (1...750).map { "btn-\($0)" }
        var nodesA: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Large Window",
                    screenRectPt: CGRect(x: 0, y: 0, width: 1200, height: 900),
                    windowNumber: 101,
                    children: manyButtonIDs
                ),
                simulatedLatencyNs: 20_000
            )
        ]
        for idx in 1...750 {
            nodesA["btn-\(idx)"] = SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Item \(idx)",
                    screenRectPt: CGRect(x: 20, y: CGFloat(idx * 4), width: 120, height: 20)
                ),
                simulatedLatencyNs: 20_000
            )
        }

        let driverA = SimulatedAXDriver(
            clock: clockA,
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodesA
        )
        let snapshotterA = AXSnapshotter(registry: AXElementRegistry(testDriver: driverA, clock: clockA))
        let snapshotA = await snapshotterA.captureSnapshot(epoch: 3)

        XCTAssertTrue(snapshotA.isPartialSnapshot)
        XCTAssertEqual(driverA.inspectedNodeOrder().count, 600)
        XCTAssertLessThanOrEqual(snapshotA.candidates.count, 600)
        XCTAssertEqual(snapshotA.candidates.count, 599) // 1 AXWindow + 599 AXButtons = 600 visited nodes

        // Case B: Exactly 600 unique nodes (1 AXWindow + 599 AXButtons) -> completes cleanly (isPartialSnapshot == false).
        let clockB = SimulatedPerceptionClock()
        let exactButtonIDs = (1...599).map { "btn-\($0)" }
        var nodesB: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Exact 600 Tree",
                    screenRectPt: CGRect(x: 0, y: 0, width: 1200, height: 900),
                    windowNumber: 101,
                    children: exactButtonIDs
                ),
                simulatedLatencyNs: 20_000
            )
        ]
        for idx in 1...599 {
            nodesB["btn-\(idx)"] = SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Item \(idx)",
                    screenRectPt: CGRect(x: 20, y: CGFloat(idx * 4), width: 120, height: 20)
                ),
                simulatedLatencyNs: 20_000
            )
        }

        let driverB = SimulatedAXDriver(
            clock: clockB,
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodesB
        )
        let snapshotterB = AXSnapshotter(registry: AXElementRegistry(testDriver: driverB, clock: clockB))
        let snapshotB = await snapshotterB.captureSnapshot(epoch: 4)

        XCTAssertFalse(snapshotB.isPartialSnapshot)
        XCTAssertEqual(driverB.inspectedNodeOrder().count, 600)
        XCTAssertEqual(snapshotB.candidates.count, 599)
    }

    func testActiveOverlaysAndOpenMenusPrioritizedWhileClosedMenuSubtreesAreSkipped() async {
        let clock = SimulatedPerceptionClock()

        let backgroundCellIDs = (1...650).map { "cell-\($0)" }
        let closedMenuItemIDs = (1...200).map { "closed-item-\($0)" }

        var nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Spreadsheet",
                    screenRectPt: CGRect(x: 50, y: 50, width: 1100, height: 800),
                    windowNumber: 101,
                    children: ["scroll-grid", "modal-overlay", "popover-1"]
                )
            ),
            "scroll-grid": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXScrollArea",
                    screenRectPt: CGRect(x: 60, y: 100, width: 1000, height: 700),
                    children: backgroundCellIDs
                )
            ),
            "modal-overlay": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXSheet",
                    screenRectPt: CGRect(x: 350, y: 120, width: 420, height: 220),
                    children: ["overlay-save-btn", "overlay-cancel-btn"]
                )
            ),
            "overlay-save-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Save Changes",
                    screenRectPt: CGRect(x: 640, y: 290, width: 110, height: 32)
                )
            ),
            "overlay-cancel-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Cancel",
                    screenRectPt: CGRect(x: 520, y: 290, width: 100, height: 32)
                )
            ),
            "popover-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXPopover",
                    screenRectPt: CGRect(x: 700, y: 160, width: 240, height: 140),
                    children: ["popover-legend-right"]
                )
            ),
            "popover-legend-right": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXRadioButton",
                    title: "Legend Right",
                    screenRectPt: CGRect(x: 720, y: 190, width: 160, height: 24)
                )
            ),
            "menubar": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXMenuBar",
                    screenRectPt: CGRect(x: 0, y: 0, width: 1512, height: 32),
                    children: ["mbi-closed-edit", "mbi-open-format"]
                )
            ),
            "mbi-closed-edit": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXMenuBarItem",
                    title: "Edit",
                    selected: false,
                    screenRectPt: CGRect(x: 120, y: 0, width: 50, height: 32),
                    children: ["menu-closed-edit"]
                )
            ),
            "menu-closed-edit": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXMenu",
                    screenRectPt: nil, // Closed menu has no on-screen bounds
                    children: closedMenuItemIDs
                )
            ),
            "mbi-open-format": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXMenuBarItem",
                    title: "Format",
                    selected: true,
                    screenRectPt: CGRect(x: 180, y: 0, width: 70, height: 32),
                    children: ["menu-open-format"]
                )
            ),
            "menu-open-format": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXMenu",
                    screenRectPt: CGRect(x: 180, y: 32, width: 220, height: 120),
                    children: ["open-item-bar-chart"]
                )
            ),
            "open-item-bar-chart": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXMenuItem",
                    title: "Bar Chart",
                    screenRectPt: CGRect(x: 184, y: 40, width: 212, height: 24)
                )
            )
        ]

        for idx in 1...650 {
            nodes["cell-\(idx)"] = SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXCell",
                    title: "Cell \(idx)",
                    screenRectPt: CGRect(x: 70, y: CGFloat(100 + idx), width: 80, height: 18)
                )
            )
        }
        for idx in 1...200 {
            nodes["closed-item-\(idx)"] = SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXMenuItem",
                    title: "Hidden \(idx)",
                    screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 20)
                )
            )
        }

        let driver = SimulatedAXDriver(
            clock: clock,
            roots: AXSimulatedRootSnapshot(
                focusedWindow: "win-1",
                windows: ["win-1"],
                menuBar: "menubar"
            ),
            nodes: nodes
        )
        let snapshotter = AXSnapshotter(registry: AXElementRegistry(testDriver: driver, clock: clock))
        let snapshot = await snapshotter.captureSnapshot(epoch: 5)

        let titles = Set(snapshot.candidates.compactMap(\.title))
        XCTAssertTrue(snapshot.isPartialSnapshot) // Capped at 600 visited nodes out of 650+ cells
        XCTAssertTrue(titles.contains("Save Changes"))
        XCTAssertTrue(titles.contains("Cancel"))
        XCTAssertTrue(titles.contains("Legend Right"))
        XCTAssertTrue(titles.contains("Bar Chart"))
        XCTAssertFalse(titles.contains("Hidden 1"))
        XCTAssertFalse(driver.inspectedNodeOrder().contains("closed-item-1"))
    }

    func testAXElementRegistryActionPerformingZOrderAndAutomaticEpochEviction() async {
        let clock = SimulatedPerceptionClock()
        let selfPID: Int32 = 9000

        let nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Grid Fixture",
                    screenRectPt: CGRect(x: 100, y: 100, width: 600, height: 400),
                    windowNumber: 101,
                    children: ["step-1-btn", "draft-editor"]
                )
            ),
            "step-1-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Step 1",
                    screenRectPt: CGRect(x: 140, y: 160, width: 120, height: 36)
                )
            ),
            "draft-editor": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXTextArea",
                    valuePreview: "編集中ドラフト",
                    focused: true,
                    screenRectPt: CGRect(x: 140, y: 240, width: 320, height: 80)
                )
            )
        ]

        // Skydive's own floating HUD window (ownerPID == selfPID) sits above window 101 in z-order
        // and MUST NOT cause target window 101 to report isFrontmostLayer == false.
        let initialWindows: [AXOnScreenWindowDescriptor] = [
            AXOnScreenWindowDescriptor(
                windowID: 500,
                ownerPID: selfPID,
                layer: 3,
                boundsQuartzPt: CGRect(x: 100, y: 20, width: 520, height: 180),
                title: "Skydive HUD"
            ),
            AXOnScreenWindowDescriptor(
                windowID: 101,
                ownerPID: 4242,
                layer: 0,
                boundsQuartzPt: CGRect(x: 100, y: 100, width: 600, height: 400),
                title: "Grid Fixture"
            )
        ]

        let driver = SimulatedAXDriver(
            clock: clock,
            selfPID: selfPID,
            windows: initialWindows,
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )
        let registry = AXElementRegistry(testDriver: driver, clock: clock, maxRetainedEpochs: 1)
        let snapshotter = AXSnapshotter(registry: registry)

        let snap10 = await snapshotter.captureSnapshot(epoch: 10)
        XCTAssertEqual(snap10.epoch, 10)
        XCTAssertEqual(snap10.windowID, 101)
        XCTAssertEqual(snap10.windowTitle, "Grid Fixture")
        XCTAssertEqual(snap10.candidates.count, 2)
        XCTAssertEqual(snap10.candidates[0].id, "#e1")
        XCTAssertEqual(snap10.candidates[1].id, "#e2")
        XCTAssertEqual(snap10.candidates[1].valuePreview, "編集中ドラフト")

        // Verify AXActionPerforming calls on active epoch 10.
        let liveBefore = await registry.liveElementState(epoch: 10, candidateID: "#e1")
        XCTAssertEqual(
            liveBefore,
            AXLiveElementState(
                windowID: 101,
                isFrontmostLayer: true,
                screenRectPt: CGRect(x: 140, y: 160, width: 120, height: 36)
            )
        )

        let pressed = await registry.performPress(epoch: 10, candidateID: "#e1")
        XCTAssertTrue(pressed)
        XCTAssertEqual(driver.pressedNodeIDs(), ["step-1-btn"])

        let focused = await registry.focusElement(epoch: 10, candidateID: "#e2")
        XCTAssertTrue(focused)
        XCTAssertEqual(driver.focusedStates()["draft-editor"], true)

        let updatedText = await registry.setValue("完了テキスト", epoch: 10, candidateID: "#e2")
        XCTAssertTrue(updatedText)
        XCTAssertEqual(driver.writtenValues()["draft-editor"], "完了テキスト")

        // Simulate an unapproved third-party window swapping in front of #e1's rect (T5d / §4.8 z-order guard).
        driver.mutate { state in
            state.windows.insert(
                AXOnScreenWindowDescriptor(
                    windowID: 777,
                    ownerPID: 8888,
                    layer: 0,
                    boundsQuartzPt: CGRect(x: 120, y: 140, width: 300, height: 200),
                    title: "Intruder Window"
                ),
                at: 1
            )
        }
        let liveObscured = await registry.liveElementState(epoch: 10, candidateID: "#e1")
        XCTAssertEqual(liveObscured?.isFrontmostLayer, false)

        // Capture epoch 11 -> epoch 10 handles MUST be evicted automatically.
        let snap11 = await snapshotter.captureSnapshot(epoch: 11)
        XCTAssertEqual(snap11.epoch, 11)
        let retained = await registry.retainedEpochs()
        XCTAssertEqual(retained, Set([11]))

        let evictedLive = await registry.liveElementState(epoch: 10, candidateID: "#e1")
        let evictedPress = await registry.performPress(epoch: 10, candidateID: "#e1")
        let evictedSetVal = await registry.setValue("stale", epoch: 10, candidateID: "#e2")
        let evictedFocus = await registry.focusElement(epoch: 10, candidateID: "#e2")
        XCTAssertNil(evictedLive)
        XCTAssertFalse(evictedPress)
        XCTAssertFalse(evictedSetVal)
        XCTAssertFalse(evictedFocus)

        // Epoch 11 handle remains live and operable.
        let activePress11 = await registry.performPress(epoch: 11, candidateID: "#e1")
        XCTAssertTrue(activePress11)
    }

    func testLiveElementStateUsesScopedZOrderSkipsRedundantFrontmostRPCAndPreservesFailClosedChecks() async {
        let clock = SimulatedPerceptionClock()
        let selfPID: Int32 = 9000

        let nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "SkydiveGridFixture",
                    screenRectPt: CGRect(x: 100, y: 100, width: 560, height: 340),
                    windowNumber: 501,
                    children: ["drag-pad", "draft-text", "step-1-btn"]
                )
            ),
            "drag-pad": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXGroup",
                    title: "T4a Drag Surface",
                    screenRectPt: CGRect(x: 120, y: 130, width: 520, height: 48)
                )
            ),
            "draft-text": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXTextArea",
                    valuePreview: "編集中ドラフト",
                    focused: true,
                    screenRectPt: CGRect(x: 120, y: 190, width: 520, height: 64)
                )
            ),
            "step-1-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Step 1",
                    screenRectPt: CGRect(x: 120, y: 280, width: 156, height: 48)
                )
            )
        ]

        let hudWin = AXOnScreenWindowDescriptor(
            windowID: 500,
            ownerPID: selfPID,
            layer: 3,
            boundsQuartzPt: CGRect(x: 300, y: 20, width: 780, height: 143),
            title: "Skydive HUD"
        )
        let fixtureWin = AXOnScreenWindowDescriptor(
            windowID: 501,
            ownerPID: 4242,
            layer: 2,
            boundsQuartzPt: CGRect(x: 100, y: 100, width: 560, height: 340),
            title: "SkydiveGridFixture"
        )
        let backgroundWin = AXOnScreenWindowDescriptor(
            windowID: 999,
            ownerPID: 7777,
            layer: 0,
            boundsQuartzPt: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            title: "Background IDE"
        )

        let driver = SimulatedAXDriver(
            clock: clock,
            selfPID: selfPID,
            windows: [hudWin, fixtureWin, backgroundWin],
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )
        let registry = AXElementRegistry(testDriver: driver, clock: clock)
        let snapshotter = AXSnapshotter(registry: registry)

        let snap = await snapshotter.captureSnapshot(epoch: 1)
        XCTAssertEqual(snap.candidates.count, 3)
        XCTAssertEqual(snap.candidates[2].id, "#e3")
        XCTAssertEqual(snap.candidates[2].title, "Step 1")
        XCTAssertEqual(snap.candidates[2].windowID, 501)

        // 1. Fast path on frontmost #e3 ("Step 1"): scoped above-window query, knownWindowID=501, 0 frontmostApplication RPCs.
        driver.resetQueryCounters()
        let liveFrontmost = await registry.liveElementState(epoch: 1, candidateID: "#e3")
        XCTAssertEqual(
            liveFrontmost,
            AXLiveElementState(
                windowID: 501,
                isFrontmostLayer: true,
                screenRectPt: CGRect(x: 120, y: 280, width: 156, height: 48)
            )
        )
        let fastCounters = driver.queryCounters()
        XCTAssertEqual(fastCounters.frontmost, 0, "Frontmost window without layer-0 intruder must skip frontmostApplication RPC")
        XCTAssertEqual(fastCounters.fullWindows, 0, "Pre-fire guard must not enumerate full desktop windows")
        XCTAssertEqual(fastCounters.scopedWindowIDs, [501])
        XCTAssertEqual(fastCounters.knownWindowIDs, [501])

        // 2. Overlapping third-party window ahead of 501 fails closed via scoped slice with 0 frontmostApplication RPCs.
        driver.mutate { state in
            state.windows.insert(
                AXOnScreenWindowDescriptor(
                    windowID: 777,
                    ownerPID: 8888,
                    layer: 0,
                    boundsQuartzPt: CGRect(x: 110, y: 270, width: 200, height: 100),
                    title: "Overlapping Dialog"
                ),
                at: 1
            )
        }
        driver.resetQueryCounters()
        let occludedState = await registry.liveElementState(epoch: 1, candidateID: "#e3")
        XCTAssertEqual(occludedState?.isFrontmostLayer, false)
        XCTAssertEqual(driver.queryCounters().frontmost, 0)

        // 3. Non-overlapping layer-0 window from another app ahead of 501 lazily consults frontmostApplication.
        driver.mutate { state in
            state.windows = [
                hudWin,
                AXOnScreenWindowDescriptor(
                    windowID: 888,
                    ownerPID: 8888,
                    layer: 0,
                    boundsQuartzPt: CGRect(x: 900, y: 500, width: 300, height: 200),
                    title: "Side Window"
                ),
                fixtureWin
            ]
            state.frontmostApp = AXFrontmostApplicationDescriptor(pid: 8888, bundleID: "com.other.app", localizedName: "Other")
        }
        driver.resetQueryCounters()
        let supersededState = await registry.liveElementState(epoch: 1, candidateID: "#e3")
        XCTAssertEqual(supersededState?.isFrontmostLayer, false)
        XCTAssertEqual(driver.queryCounters().frontmost, 1)

        // 4. Ordered-out / closed target window (501 absent from on-screen list) fails closed immediately.
        driver.mutate { state in
            state.windows = [hudWin, backgroundWin]
            state.frontmostApp = AXFrontmostApplicationDescriptor(pid: 4242, bundleID: "app.skydive.gridfixture", localizedName: "SkydiveGridFixture")
        }
        driver.resetQueryCounters()
        let closedWinState = await registry.liveElementState(epoch: 1, candidateID: "#e3")
        XCTAssertEqual(closedWinState?.isFrontmostLayer, false)
    }

    func testBoundedMultiEpochRetentionKeepsDecisionEpochLiveAcrossNewerCapturesAndEvictsOldestFailClosed() async {
        XCTAssertEqual(AXElementRegistry.defaultMaxRetainedEpochs, 32)

        let clock = SimulatedPerceptionClock()
        let selfPID: Int32 = 9000
        let initialButtonRect = CGRect(x: 140, y: 160, width: 120, height: 36)

        let nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Chart Fixture",
                    screenRectPt: CGRect(x: 100, y: 100, width: 600, height: 400),
                    windowNumber: 101,
                    children: ["bar-btn", "notes-field"]
                )
            ),
            "bar-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "棒",
                    screenRectPt: initialButtonRect
                )
            ),
            "notes-field": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXTextArea",
                    valuePreview: "初期メモ",
                    focused: false,
                    screenRectPt: CGRect(x: 140, y: 240, width: 320, height: 80)
                )
            )
        ]

        let driver = SimulatedAXDriver(
            clock: clock,
            selfPID: selfPID,
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )

        // 1. Default registry retains recent epochs across concurrent/slow-turn captures instead of evicting after 1.
        let defaultRegistry = AXElementRegistry(testDriver: driver, clock: clock)
        let defaultSnapshotter = AXSnapshotter(registry: defaultRegistry)
        for ep: UInt64 in 1...5 {
            _ = await defaultSnapshotter.captureSnapshot(epoch: ep)
        }
        let defaultRetained = await defaultRegistry.retainedEpochs()
        XCTAssertEqual(defaultRetained, Set([1, 2, 3, 4, 5]))
        let defaultEpoch1Live = await defaultRegistry.liveElementState(epoch: 1, candidateID: "#e1")
        XCTAssertEqual(defaultEpoch1Live?.isFrontmostLayer, true)
        XCTAssertEqual(defaultEpoch1Live?.screenRectPt, initialButtonRect)

        // 2. Bounded ring (`maxRetainedEpochs: 4`) keeps decision epoch 10 live across epochs 11..13,
        //    still performs live AX rect/existence checks, and evicts epoch 10 fail-closed once epoch 14 arrives.
        let boundedRegistry = AXElementRegistry(testDriver: driver, clock: clock, maxRetainedEpochs: 4)
        let boundedSnapshotter = AXSnapshotter(registry: boundedRegistry)

        let decisionSnap = await boundedSnapshotter.captureSnapshot(epoch: 10)
        XCTAssertEqual(decisionSnap.epoch, 10)
        XCTAssertEqual(decisionSnap.candidates.map(\.id), ["#e1", "#e2"])

        _ = await boundedSnapshotter.captureSnapshot(epoch: 11)
        _ = await boundedSnapshotter.captureSnapshot(epoch: 12)
        _ = await boundedSnapshotter.captureSnapshot(epoch: 13)

        let retainedWithinBound = await boundedRegistry.retainedEpochs()
        XCTAssertEqual(retainedWithinBound, Set([10, 11, 12, 13]))

        let liveEpoch10 = await boundedRegistry.liveElementState(epoch: 10, candidateID: "#e1")
        XCTAssertEqual(
            liveEpoch10,
            AXLiveElementState(
                windowID: 101,
                isFrontmostLayer: true,
                screenRectPt: initialButtonRect
            )
        )
        let pressEpoch10 = await boundedRegistry.performPress(epoch: 10, candidateID: "#e1")
        let focusEpoch10 = await boundedRegistry.focusElement(epoch: 10, candidateID: "#e2")
        let setValEpoch10 = await boundedRegistry.setValue("更新メモ", epoch: 10, candidateID: "#e2")
        XCTAssertTrue(pressEpoch10)
        XCTAssertTrue(focusEpoch10)
        XCTAssertTrue(setValEpoch10)

        // Live AX drift and element removal are queried fresh (never stale-cached) for retained epoch 10.
        let shiftedRect = CGRect(x: 154, y: 160, width: 120, height: 36)
        driver.mutate { state in
            state.nodes["bar-btn"]?.snapshot.screenRectPt = shiftedRect
        }
        let driftedLiveEpoch10 = await boundedRegistry.liveElementState(epoch: 10, candidateID: "#e1")
        XCTAssertEqual(driftedLiveEpoch10?.screenRectPt, shiftedRect)

        let savedBarSpec = nodes["bar-btn"]!
        driver.mutate { state in
            state.nodes.removeValue(forKey: "bar-btn")
        }
        let vanishedLiveEpoch10 = await boundedRegistry.liveElementState(epoch: 10, candidateID: "#e1")
        XCTAssertNil(vanishedLiveEpoch10)
        driver.mutate { state in
            state.nodes["bar-btn"] = savedBarSpec
        }

        // Capturing epoch 14 pushes epoch 10 outside the 4-epoch retention ring -> fail-closed nil/false.
        _ = await boundedSnapshotter.captureSnapshot(epoch: 14)
        let retainedAfterOverflow = await boundedRegistry.retainedEpochs()
        XCTAssertEqual(retainedAfterOverflow, Set([11, 12, 13, 14]))

        let expiredLive = await boundedRegistry.liveElementState(epoch: 10, candidateID: "#e1")
        let expiredPress = await boundedRegistry.performPress(epoch: 10, candidateID: "#e1")
        let expiredSetVal = await boundedRegistry.setValue("拒否", epoch: 10, candidateID: "#e2")
        let expiredFocus = await boundedRegistry.focusElement(epoch: 10, candidateID: "#e2")
        let unknownEpochLive = await boundedRegistry.liveElementState(epoch: 999, candidateID: "#e1")
        XCTAssertNil(expiredLive)
        XCTAssertFalse(expiredPress)
        XCTAssertFalse(expiredSetVal)
        XCTAssertFalse(expiredFocus)
        XCTAssertNil(unknownEpochLive)

        // Epochs 11..14 inside the ring remain live.
        let activeEpoch11Live = await boundedRegistry.liveElementState(epoch: 11, candidateID: "#e1")
        XCTAssertEqual(activeEpoch11Live?.isFrontmostLayer, true)
    }

    func testFullDisplaySystemAndOverlayBackdropsDoNotFalselyOccludeWhileRealOccludersBlock() async {
        let clock = SimulatedPerceptionClock()
        let selfPID: Int32 = 9000
        let targetPID: Int32 = 4242
        let targetWindowID: UInt32 = 501
        let fullDisplayBounds = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)
        let targetWindowBounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let buttonRect = CGRect(x: 140, y: 150, width: 120, height: 36)

        let nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "SkydiveChartFixture",
                    screenRectPt: targetWindowBounds,
                    windowNumber: targetWindowID,
                    children: ["bar-chart-btn"]
                )
            ),
            "bar-chart-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "棒グラフ",
                    screenRectPt: buttonRect,
                    windowNumber: targetWindowID
                )
            )
        ]

        let fullDisplayOverlay = AXOnScreenWindowDescriptor(
            windowID: 901,
            ownerPID: 80_507,
            layer: 102,
            boundsQuartzPt: fullDisplayBounds,
            title: "Transparent Overlay"
        )
        let fullDisplayDock = AXOnScreenWindowDescriptor(
            windowID: 902,
            ownerPID: 555,
            layer: 20,
            boundsQuartzPt: fullDisplayBounds,
            title: "Dock"
        )
        let targetLayer2Window = AXOnScreenWindowDescriptor(
            windowID: targetWindowID,
            ownerPID: targetPID,
            layer: 2,
            boundsQuartzPt: targetWindowBounds,
            title: "SkydiveChartFixture"
        )
        let targetLayer0Window = AXOnScreenWindowDescriptor(
            windowID: targetWindowID,
            ownerPID: targetPID,
            layer: 0,
            boundsQuartzPt: targetWindowBounds,
            title: "SkydiveChartFixture"
        )

        let driver = SimulatedAXDriver(
            clock: clock,
            selfPID: selfPID,
            frontmostApp: AXFrontmostApplicationDescriptor(
                pid: targetPID,
                bundleID: "app.skydive.chartfixture",
                localizedName: "SkydiveChartFixture"
            ),
            windows: [fullDisplayOverlay, fullDisplayDock, targetLayer2Window],
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )
        let registry = AXElementRegistry(testDriver: driver, clock: clock)
        let snapshotter = AXSnapshotter(registry: registry)

        let snapshot = await snapshotter.captureSnapshot(epoch: 1)
        XCTAssertEqual(snapshot.candidates.count, 1)
        XCTAssertEqual(snapshot.candidates[0].id, "#e1")
        XCTAssertEqual(snapshot.candidates[0].title, "棒グラフ")

        // (a) Full-display Dock (layer=20) and full-display transparent overlay (layer=102)
        // ahead of a layer=2 (and layer=0) target window MUST NOT falsely occlude.
        let elementBehindBackdropsLayer2 = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        let windowBehindBackdropsLayer2 = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(elementBehindBackdropsLayer2?.isFrontmostLayer, true)
        XCTAssertEqual(windowBehindBackdropsLayer2?.isFrontmostLayer, true)

        driver.mutate { state in
            state.windows = [fullDisplayOverlay, fullDisplayDock, targetLayer0Window]
        }
        let elementBehindBackdropsLayer0 = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        let windowBehindBackdropsLayer0 = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(elementBehindBackdropsLayer0?.isFrontmostLayer, true)
        XCTAssertEqual(windowBehindBackdropsLayer0?.isFrontmostLayer, true)

        // (b) Fullscreen layer=0 normal app window (0, 0, 3840, 2160) ahead of target MUST occlude.
        let fullscreenNormalAppWindow = AXOnScreenWindowDescriptor(
            windowID: 910,
            ownerPID: 7_777,
            layer: 0,
            boundsQuartzPt: fullDisplayBounds,
            title: "Fullscreen Browser"
        )
        driver.mutate { state in
            state.windows = [fullDisplayOverlay, fullDisplayDock, fullscreenNormalAppWindow, targetLayer0Window]
        }
        let elementBehindFullscreenLayer0 = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        let windowBehindFullscreenLayer0 = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(elementBehindFullscreenLayer0?.isFrontmostLayer, false)
        XCTAssertEqual(windowBehindFullscreenLayer0?.isFrontmostLayer, false)

        // (c) Non-fullscreen layer=101 popup menu (120, 120, 240, 200) overlapping target MUST occlude.
        let popupMenuWindow = AXOnScreenWindowDescriptor(
            windowID: 911,
            ownerPID: 6_666,
            layer: 101,
            boundsQuartzPt: CGRect(x: 120, y: 120, width: 240, height: 200),
            title: "PopUpMenu"
        )
        driver.mutate { state in
            state.windows = [fullDisplayOverlay, popupMenuWindow, fullDisplayDock, targetLayer2Window]
        }
        let elementBehindPopupMenu = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        let windowBehindPopupMenu = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(elementBehindPopupMenu?.isFrontmostLayer, false)
        XCTAssertEqual(windowBehindPopupMenu?.isFrontmostLayer, false)

        // (d) layer=1500 (assistiveTechHighWindow) window overlapping target MUST occlude (even if full-display).
        let assistiveTechLayer = Int(CGWindowLevelForKey(.assistiveTechHighWindow))
        XCTAssertEqual(assistiveTechLayer, 1_500)
        let assistiveTechFullWindow = AXOnScreenWindowDescriptor(
            windowID: 912,
            ownerPID: 6_667,
            layer: assistiveTechLayer,
            boundsQuartzPt: fullDisplayBounds,
            title: "AssistiveTechHighFull"
        )
        driver.mutate { state in
            state.windows = [assistiveTechFullWindow, fullDisplayOverlay, fullDisplayDock, targetLayer2Window]
        }
        let elementBehindAssistiveFull = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        let windowBehindAssistiveFull = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(elementBehindAssistiveFull?.isFrontmostLayer, false)
        XCTAssertEqual(windowBehindAssistiveFull?.isFrontmostLayer, false)

        let assistiveTechPartialWindow = AXOnScreenWindowDescriptor(
            windowID: 913,
            ownerPID: 6_667,
            layer: assistiveTechLayer,
            boundsQuartzPt: CGRect(x: 120, y: 120, width: 300, height: 220),
            title: "AssistiveTechHighOverlay"
        )
        driver.mutate { state in
            state.windows = [assistiveTechPartialWindow, fullDisplayOverlay, fullDisplayDock, targetLayer2Window]
        }
        let elementBehindAssistivePartial = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        let windowBehindAssistivePartial = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(elementBehindAssistivePartial?.isFrontmostLayer, false)
        XCTAssertEqual(windowBehindAssistivePartial?.isFrontmostLayer, false)

        // Also exercise the resolvedWindowID == 0 fallback path in liveElementState (app-root child without windowNumber).
        driver.mutate { state in
            state.windows = []
            state.roots = AXSimulatedRootSnapshot(children: ["windowless-btn"])
            state.nodes["windowless-btn"] = SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Windowless Action",
                    screenRectPt: buttonRect,
                    windowNumber: nil
                )
            )
        }
        let windowlessSnap = await snapshotter.captureSnapshot(epoch: 2)
        XCTAssertEqual(windowlessSnap.candidates.first?.windowID, 0)

        driver.mutate { state in
            state.windows = [fullDisplayOverlay, fullDisplayDock, targetLayer2Window]
        }
        let windowlessBehindBackdrops = await registry.liveElementState(epoch: 2, candidateID: "#e1")
        XCTAssertEqual(windowlessBehindBackdrops?.windowID, 0)
        XCTAssertEqual(windowlessBehindBackdrops?.isFrontmostLayer, true)

        driver.mutate { state in
            state.windows = [fullDisplayOverlay, popupMenuWindow, fullDisplayDock, targetLayer2Window]
        }
        let windowlessBehindPopup = await registry.liveElementState(epoch: 2, candidateID: "#e1")
        XCTAssertEqual(windowlessBehindPopup?.isFrontmostLayer, false)
    }

    func testActiveDisplayBoundsQueriedLazilyOnlyWhenBackdropLayerAheadAndAtMostOncePerCall() async {
        let clock = SimulatedPerceptionClock()
        let selfPID: Int32 = 9000
        let targetPID: Int32 = 4242
        let targetWindowID: UInt32 = 501
        let fullDisplayBounds = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)
        let targetWindowBounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let buttonRect = CGRect(x: 140, y: 150, width: 120, height: 36)

        let nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "SkydiveGridFixture",
                    screenRectPt: targetWindowBounds,
                    windowNumber: targetWindowID,
                    children: ["step-1-btn"]
                )
            ),
            "step-1-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Step 1",
                    screenRectPt: buttonRect,
                    windowNumber: targetWindowID
                )
            )
        ]

        let hudWindow = AXOnScreenWindowDescriptor(
            windowID: 500,
            ownerPID: selfPID,
            layer: 25,
            boundsQuartzPt: CGRect(x: 300, y: 20, width: 700, height: 140),
            title: "Skydive HUD"
        )
        let sideLayer0Window = AXOnScreenWindowDescriptor(
            windowID: 880,
            ownerPID: 7_777,
            layer: 0,
            boundsQuartzPt: CGRect(x: 1_200, y: 100, width: 400, height: 300),
            title: "Non-Overlapping Layer 0"
        )
        let sideLayer19Window = AXOnScreenWindowDescriptor(
            windowID: 881,
            ownerPID: 7_778,
            layer: 19,
            boundsQuartzPt: CGRect(x: 1_200, y: 450, width: 400, height: 200),
            title: "Below Dock Layer"
        )
        let sideScreenSaverWindow = AXOnScreenWindowDescriptor(
            windowID: 882,
            ownerPID: 7_779,
            layer: 1_000,
            boundsQuartzPt: CGRect(x: 1_200, y: 700, width: 400, height: 200),
            title: "ScreenSaver Layer"
        )
        let targetWindow = AXOnScreenWindowDescriptor(
            windowID: targetWindowID,
            ownerPID: targetPID,
            layer: 0,
            boundsQuartzPt: targetWindowBounds,
            title: "SkydiveGridFixture"
        )

        let driver = SimulatedAXDriver(
            clock: clock,
            selfPID: selfPID,
            frontmostApp: AXFrontmostApplicationDescriptor(
                pid: targetPID,
                bundleID: "app.skydive.gridfixture",
                localizedName: "SkydiveGridFixture"
            ),
            windows: [hudWindow, sideLayer19Window, sideScreenSaverWindow, sideLayer0Window, targetWindow],
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )
        let registry = AXElementRegistry(testDriver: driver, clock: clock)
        let snapshotter = AXSnapshotter(registry: registry)

        _ = await snapshotter.captureSnapshot(epoch: 1)

        // 1. No ahead window in 20..<1000 (HUD is filtered out by selfPID; others are layer 0, 19, 1000):
        //    activeDisplayBoundsQuartzPt() MUST NOT be called (count == 0).
        driver.resetQueryCounters()
        let noBackdropElement = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        XCTAssertEqual(noBackdropElement?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 0)

        driver.resetQueryCounters()
        let noBackdropWindow = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(noBackdropWindow?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 0)

        // 2. Single layer=102 full-display backdrop ahead:
        //    activeDisplayBoundsQuartzPt() MUST be called exactly once (count == 1).
        let fullDisplayOverlay102 = AXOnScreenWindowDescriptor(
            windowID: 901,
            ownerPID: 80_507,
            layer: 102,
            boundsQuartzPt: fullDisplayBounds,
            title: "Transparent Overlay"
        )
        driver.mutate { state in
            state.windows = [fullDisplayOverlay102, targetWindow]
        }

        driver.resetQueryCounters()
        let singleBackdropElement = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        XCTAssertEqual(singleBackdropElement?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 1)

        driver.resetQueryCounters()
        let singleBackdropWindow = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(singleBackdropWindow?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 1)

        // 3. Multiple 20..<1000 windows ahead (layer=102 backdrop + layer=20 Dock + non-overlapping layer=101 popup):
        //    activeDisplayBoundsQuartzPt() MUST still be called at most once per invocation (count == 1).
        let fullDisplayDock20 = AXOnScreenWindowDescriptor(
            windowID: 902,
            ownerPID: 555,
            layer: 20,
            boundsQuartzPt: fullDisplayBounds,
            title: "Dock"
        )
        let sidePopup101 = AXOnScreenWindowDescriptor(
            windowID: 903,
            ownerPID: 6_666,
            layer: 101,
            boundsQuartzPt: CGRect(x: 1_200, y: 120, width: 200, height: 160),
            title: "Side Popup"
        )
        driver.mutate { state in
            state.windows = [fullDisplayOverlay102, sidePopup101, fullDisplayDock20, targetWindow]
        }

        driver.resetQueryCounters()
        let multiBackdropElement = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        XCTAssertEqual(multiBackdropElement?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 1)

        driver.resetQueryCounters()
        let multiBackdropWindow = await registry.liveWindowState(windowID: targetWindowID, ownerPID: targetPID)
        XCTAssertEqual(multiBackdropWindow?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 1)

        // 4. Also verify resolvedWindowID == 0 fallback branch in liveElementState obeys lazy 0 vs 1 call counts.
        driver.mutate { state in
            state.windows = []
            state.roots = AXSimulatedRootSnapshot(children: ["windowless-btn"])
            state.nodes["windowless-btn"] = SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "Windowless",
                    screenRectPt: buttonRect,
                    windowNumber: nil
                )
            )
        }
        let windowlessSnap = await snapshotter.captureSnapshot(epoch: 2)
        XCTAssertEqual(windowlessSnap.candidates.first?.windowID, 0)

        driver.mutate { state in
            state.windows = [sideLayer19Window, sideLayer0Window, targetWindow]
        }
        driver.resetQueryCounters()
        let windowlessNoBackdrop = await registry.liveElementState(epoch: 2, candidateID: "#e1")
        XCTAssertEqual(windowlessNoBackdrop?.windowID, 0)
        XCTAssertEqual(windowlessNoBackdrop?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 0)

        driver.mutate { state in
            state.windows = [fullDisplayOverlay102, sidePopup101, fullDisplayDock20, targetWindow]
        }
        driver.resetQueryCounters()
        let windowlessMultiBackdrop = await registry.liveElementState(epoch: 2, candidateID: "#e1")
        XCTAssertEqual(windowlessMultiBackdrop?.windowID, 0)
        XCTAssertEqual(windowlessMultiBackdrop?.isFrontmostLayer, true)
        XCTAssertEqual(driver.activeDisplayBoundsQueryCount(), 1)
    }

    func testDefaultAXElementRegistryForwards250msActionTimeoutWhilePreserving40msWalkAndManualProbeBudgets() async {
        XCTAssertEqual(AXElementRegistry.defaultManualAccessibilityTimeoutSeconds, 0.04, accuracy: 0.0001)
        XCTAssertEqual(AXWalkConfiguration.m1Default.perCallIPCTimeoutSeconds, 0.04, accuracy: 0.0001)
        XCTAssertEqual(AXWalkConfiguration.m1Default.totalWalkDeadlineNanoseconds, 80_000_000)

        let clock = SimulatedPerceptionClock()
        let nodes: [String: SimulatedNodeSpec] = [
            "win-1": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXWindow",
                    title: "Chart Fixture",
                    screenRectPt: CGRect(x: 100, y: 100, width: 600, height: 400),
                    windowNumber: 101,
                    children: ["bar-btn"]
                )
            ),
            "bar-btn": SimulatedNodeSpec(
                snapshot: AXSimulatedNodeSnapshot(
                    role: "AXButton",
                    title: "棒グラフ",
                    screenRectPt: CGRect(x: 140, y: 160, width: 120, height: 36),
                    windowNumber: 101
                )
            )
        ]

        let driver = SimulatedAXDriver(
            clock: clock,
            roots: AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]),
            nodes: nodes
        )
        let registry = AXElementRegistry(testDriver: driver, clock: clock)
        let snapshotter = AXSnapshotter(registry: registry)

        let snapshot = await snapshotter.captureSnapshot(epoch: 1)
        XCTAssertEqual(snapshot.candidates.count, 1)
        XCTAssertEqual(snapshot.candidates[0].id, "#e1")

        // Walk IPC timeout stays 0.04 s (40 ms).
        XCTAssertEqual(driver.recordedTimeouts()["bar-btn"] ?? 0, 0.04, accuracy: 0.0001)

        // Default AXElementRegistry performPress forwards 0.25 s (250 ms) to AXSnapshotTestDriving.
        let pressed = await registry.performPress(epoch: 1, candidateID: "#e1")
        XCTAssertTrue(pressed)
        XCTAssertEqual(driver.pressedNodeIDs(), ["bar-btn"])
        XCTAssertEqual(driver.recordedPressTimeouts()["bar-btn"] ?? 0, 0.25, accuracy: 0.0001)
    }

    func testNonisolatedLiveElementStateBypassesBlockedSnapshotWalkAndRemainsLockSafeUnderConcurrentEviction() async {
        final class BlockingWalkAXDriver: AXSnapshotTestDriving, Sendable {
            private let blockOnNodeID: String
            private let enteredWalkSemaphore = DispatchSemaphore(value: 0)
            private let releaseWalkSemaphore = DispatchSemaphore(value: 0)
            private let shouldBlockLock = OSAllocatedUnfairLock(initialState: false)
            private let rectLock = OSAllocatedUnfairLock(
                initialState: CGRect(x: 180, y: 200, width: 140, height: 36)
            )

            init(blockOnNodeID: String) {
                self.blockOnNodeID = blockOnNodeID
            }

            func armWalkBlock() {
                shouldBlockLock.withLock { $0 = true }
            }

            func waitForWalkEntry(timeout: DispatchTime = .now() + .seconds(2)) -> Bool {
                enteredWalkSemaphore.wait(timeout: timeout) == .success
            }

            func releaseWalkBlock() {
                shouldBlockLock.withLock { $0 = false }
                releaseWalkSemaphore.signal()
            }

            func setButtonRect(_ rect: CGRect) {
                rectLock.withLock { $0 = rect }
            }

            func currentProcessID() -> Int32 { 9000 }

            func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor? {
                AXFrontmostApplicationDescriptor(
                    pid: 4242,
                    bundleID: "app.skydive.note-fixture",
                    localizedName: "SkydiveNoteFixture"
                )
            }

            func onScreenWindows() -> [AXOnScreenWindowDescriptor] {
                [
                    AXOnScreenWindowDescriptor(
                        windowID: 101,
                        ownerPID: 4242,
                        layer: 0,
                        boundsQuartzPt: CGRect(x: 100, y: 100, width: 800, height: 600),
                        title: "Note Fixture"
                    )
                ]
            }

            func createApplicationElement(pid: Int32) -> String? { "app-\(pid)" }

            func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
                .success(())
            }

            func copyRoots(
                appNodeID: String,
                pid: Int32,
                timeoutSeconds: Float
            ) -> Result<AXSimulatedRootSnapshot, AXIPCError> {
                .success(AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"]))
            }

            func inspectNode(
                nodeID: String,
                timeoutSeconds: Float
            ) -> Result<AXSimulatedNodeSnapshot, AXIPCError> {
                if nodeID == blockOnNodeID,
                   shouldBlockLock.withLock({ active -> Bool in
                       if active {
                           active = false
                           return true
                       }
                       return false
                   }) {
                    enteredWalkSemaphore.signal()
                    _ = releaseWalkSemaphore.wait(timeout: .now() + .seconds(2))
                }

                if nodeID == "win-1" {
                    return .success(
                        AXSimulatedNodeSnapshot(
                            role: "AXWindow",
                            title: "Note Fixture",
                            screenRectPt: CGRect(x: 100, y: 100, width: 800, height: 600),
                            windowNumber: 101,
                            children: ["save-btn"]
                        )
                    )
                }
                if nodeID == "save-btn" {
                    return .success(
                        AXSimulatedNodeSnapshot(
                            role: "AXButton",
                            title: "Save",
                            screenRectPt: rectLock.withLock { $0 },
                            windowNumber: 101
                        )
                    )
                }
                return .failure(.invalidElement)
            }

            func copyLiveRectAndWindow(
                nodeID: String,
                timeoutSeconds: Float
            ) -> Result<AXLiveRectAndWindow, AXIPCError> {
                guard nodeID == "save-btn" else {
                    return .failure(.invalidElement)
                }
                return .success(
                    AXLiveRectAndWindow(
                        screenRectPt: rectLock.withLock { $0 },
                        windowNumber: 101
                    )
                )
            }

            func performPress(nodeID: String, timeoutSeconds: Float) -> Bool { true }
            func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool { true }
            func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool { true }
        }

        let driver = BlockingWalkAXDriver(blockOnNodeID: "save-btn")
        let registry = AXElementRegistry(testDriver: driver, maxRetainedEpochs: 8)
        let snapshotter = AXSnapshotter(registry: registry)

        // 1. Register epoch 1.
        let epoch1 = await snapshotter.captureSnapshot(epoch: 1)
        XCTAssertEqual(epoch1.candidates.map(\.id), ["#e1"])

        // 2. Block actor-isolated `captureSnapshot(epoch: 2)` mid-walk on `AXElementRegistry`, and prove
        //    `nonisolated` `liveElementState` + `liveWindowState` complete without waiting on the actor queue!
        driver.armWalkBlock()
        let blockedWalkTask = Task.detached(priority: .userInitiated) {
            await snapshotter.captureSnapshot(epoch: 2)
        }
        let enteredWalk = await Task.detached(priority: .userInitiated) {
            driver.waitForWalkEntry()
        }.value
        XCTAssertTrue(enteredWalk, "Expected epoch 2 walk to hold AXElementRegistry's actor executor")

        let fastPathElementState = await Task.detached(priority: .high) {
            await registry.liveElementState(epoch: 1, candidateID: "#e1")
        }.value
        let fastPathWindowState = await Task.detached(priority: .high) {
            await registry.liveWindowState(windowID: 101, ownerPID: 4242)
        }.value

        XCTAssertEqual(fastPathElementState?.windowID, 101)
        XCTAssertEqual(fastPathElementState?.isFrontmostLayer, true)
        XCTAssertEqual(fastPathElementState?.screenRectPt, CGRect(x: 180, y: 200, width: 140, height: 36))
        XCTAssertEqual(fastPathWindowState?.windowID, 101)
        XCTAssertEqual(fastPathWindowState?.isFrontmostLayer, true)

        driver.releaseWalkBlock()
        let epoch2 = await blockedWalkTask.value
        XCTAssertEqual(epoch2.candidates.map(\.id), ["#e1"])

        // 3. Concurrent registration, ring-buffer eviction, explicit eviction, and parallel detached liveElementState reads.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for epoch in UInt64(3)...UInt64(42) {
                    driver.setButtonRect(CGRect(x: CGFloat(100 + epoch), y: 200, width: 140, height: 36))
                    _ = await snapshotter.captureSnapshot(epoch: epoch)
                    if epoch.isMultiple(of: 7) {
                        await registry.evict(epoch: epoch - 1)
                    }
                }
            }
            for reader in 0..<4 {
                group.addTask {
                    for probe in 1...40 {
                        let targetEpoch = UInt64(((probe + reader) % 42) + 1)
                        if let live = await registry.liveElementState(epoch: targetEpoch, candidateID: "#e1") {
                            XCTAssertEqual(live.windowID, 101)
                            XCTAssertTrue(live.isFrontmostLayer)
                            XCTAssertEqual(live.screenRectPt.width, 140)
                        }
                    }
                }
            }
        }

        let retained = await registry.retainedEpochs()
        XCTAssertLessThanOrEqual(retained.count, 8)
        let latestEpoch = try! XCTUnwrap(retained.max())
        let latestLive = await registry.liveElementState(epoch: latestEpoch, candidateID: "#e1")
        XCTAssertNotNil(latestLive)

        // Evicted older epoch returns nil cleanly.
        XCTAssertFalse(retained.contains(1))
        let evictedLive = await registry.liveElementState(epoch: 1, candidateID: "#e1")
        XCTAssertNil(evictedLive)
    }
}
