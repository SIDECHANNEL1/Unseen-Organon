import AppKit
import ApplicationServices
import CoreGraphics
import Dispatch
import Foundation
import SkydiveCore
import os

// MARK: - Clock & Walk Configuration

public protocol PerceptionClock: Sendable {
    func nowTicks() -> UInt64
    func nowNanoseconds() -> UInt64
}

public struct SystemPerceptionClock: PerceptionClock, Sendable {
    public init() {}

    public func nowTicks() -> UInt64 {
        MonotonicTime.nowTicks()
    }

    public func nowNanoseconds() -> UInt64 {
        MonotonicTime.nowNanoseconds()
    }
}

public struct AXWalkConfiguration: Sendable, Equatable {
    public var perCallIPCTimeoutSeconds: Float
    public var totalWalkDeadlineNanoseconds: UInt64
    public var maxVisitedNodes: Int
    public var excludeCurrentProcess: Bool

    public init(
        perCallIPCTimeoutSeconds: Float = 0.04,
        totalWalkDeadlineNanoseconds: UInt64 = 80_000_000,
        maxVisitedNodes: Int = 600,
        excludeCurrentProcess: Bool = true
    ) {
        self.perCallIPCTimeoutSeconds = max(perCallIPCTimeoutSeconds, 0.001)
        self.totalWalkDeadlineNanoseconds = totalWalkDeadlineNanoseconds
        self.maxVisitedNodes = max(maxVisitedNodes, 1)
        self.excludeCurrentProcess = excludeCurrentProcess
    }

    public static let m1Default = AXWalkConfiguration()
}

// MARK: - Sendable Test Seam Contracts (Offline Deterministic Testing Without TCC)

public struct AXFrontmostApplicationDescriptor: Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    public var localizedName: String?

    public init(pid: Int32, bundleID: String? = nil, localizedName: String? = nil) {
        self.pid = pid
        self.bundleID = bundleID
        self.localizedName = localizedName
    }
}

public struct AXOnScreenWindowDescriptor: Sendable, Equatable {
    public var windowID: UInt32
    public var ownerPID: Int32
    public var layer: Int
    public var alpha: Double
    public var boundsQuartzPt: CGRect
    public var title: String?

    public init(
        windowID: UInt32,
        ownerPID: Int32,
        layer: Int = 0,
        alpha: Double = 1.0,
        boundsQuartzPt: CGRect,
        title: String? = nil
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.boundsQuartzPt = boundsQuartzPt
        self.title = title
    }
}

public enum AXIPCError: Error, Sendable, Equatable {
    case ipcTimeout
    case apiDisabled
    case invalidElement
    case failure
}

public struct AXSimulatedRootSnapshot: Sendable, Equatable {
    public var focusedWindow: String?
    public var mainWindow: String?
    public var windows: [String]
    public var menuBar: String?
    public var extrasMenuBar: String?
    public var children: [String]

    public init(
        focusedWindow: String? = nil,
        mainWindow: String? = nil,
        windows: [String] = [],
        menuBar: String? = nil,
        extrasMenuBar: String? = nil,
        children: [String] = []
    ) {
        self.focusedWindow = focusedWindow
        self.mainWindow = mainWindow
        self.windows = windows
        self.menuBar = menuBar
        self.extrasMenuBar = extrasMenuBar
        self.children = children
    }
}

public struct AXSimulatedNodeSnapshot: Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var descriptionText: String?
    public var valuePreview: String?
    public var placeholderValue: String?
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    public var screenRectPt: CGRect?
    public var windowNumber: UInt32?
    public var visibleChildren: [String]
    public var children: [String]

    public init(
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        descriptionText: String? = nil,
        valuePreview: String? = nil,
        placeholderValue: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        selected: Bool = false,
        screenRectPt: CGRect? = nil,
        windowNumber: UInt32? = nil,
        visibleChildren: [String] = [],
        children: [String] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.descriptionText = descriptionText
        self.valuePreview = valuePreview
        self.placeholderValue = placeholderValue
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.screenRectPt = screenRectPt
        self.windowNumber = windowNumber
        self.visibleChildren = visibleChildren
        self.children = children
    }
}

public struct AXLiveRectAndWindow: Sendable, Equatable {
    public var screenRectPt: CGRect
    public var windowNumber: UInt32?

    public init(screenRectPt: CGRect, windowNumber: UInt32? = nil) {
        self.screenRectPt = screenRectPt
        self.windowNumber = windowNumber
    }
}

public protocol AXSnapshotTestDriving: Sendable {
    var runsLiveWindowQueryConcurrently: Bool { get }
    func currentProcessID() -> Int32
    func activeDisplayBoundsQuartzPt() -> [CGRect]
    func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor?
    func onScreenWindows() -> [AXOnScreenWindowDescriptor]
    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor]
    func createApplicationElement(pid: Int32) -> String?
    func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError>
    func copyRoots(appNodeID: String, pid: Int32, timeoutSeconds: Float) -> Result<AXSimulatedRootSnapshot, AXIPCError>
    func inspectNode(nodeID: String, timeoutSeconds: Float) -> Result<AXSimulatedNodeSnapshot, AXIPCError>
    func copyLiveRectAndWindow(nodeID: String, timeoutSeconds: Float) -> Result<AXLiveRectAndWindow, AXIPCError>
    func copyLiveRectAndWindow(
        nodeID: String,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError>
    func setManualAccessibility(
        appNodeID: String,
        enabled: Bool,
        timeoutSeconds: Float
    ) -> Result<Void, AXIPCError>
    func performPress(nodeID: String, timeoutSeconds: Float) -> Bool
    func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool
    func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool
}

public extension AXSnapshotTestDriving {
    var runsLiveWindowQueryConcurrently: Bool {
        false
    }

    func activeDisplayBoundsQuartzPt() -> [CGRect] {
        [
            CGRect(x: 0, y: 0, width: 3_840, height: 2_160),
            CGRect(x: 0, y: 0, width: 1_512, height: 982),
            CGRect(x: 0, y: 0, width: 1_440, height: 900)
        ]
    }

    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor] {
        let allWindows = onScreenWindows()
        guard relativeToWindowID > 0 else {
            return allWindows
        }
        guard let targetIndex = allWindows.firstIndex(where: { $0.windowID == relativeToWindowID }) else {
            return []
        }
        return Array(allWindows[0...targetIndex])
    }

    func copyLiveRectAndWindow(
        nodeID: String,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError> {
        copyLiveRectAndWindow(nodeID: nodeID, timeoutSeconds: timeoutSeconds)
    }

    func setManualAccessibility(
        appNodeID: String,
        enabled: Bool,
        timeoutSeconds: Float
    ) -> Result<Void, AXIPCError> {
        .failure(.failure)
    }
}

// MARK: - Actor-Confined AXElementRegistry

public actor AXElementRegistry: AXActionPerforming {
    public static let manualAccessibilityAttribute = "AXManualAccessibility"
    public static let defaultManualAccessibilityTimeoutSeconds: Float = 0.04
    /// Bounded ring of recent observation epochs retained so slow external reasoning turns (`5–20 s`)
    /// can still run live pre-fire AX verification (`liveElementState(epoch:candidateID:)`) against
    /// their decision snapshot epoch when newer snapshots are captured concurrently.
    ///
    /// Memory bound: each walk visits at most `AXWalkConfiguration.maxVisitedNodes` (`<= 600`) nodes and
    /// stores only lightweight `RegisteredEntry` handles (`LiveAXHandle` `CFTypeRef` + `pid` + `windowID`
    /// + `isOverlaySubtree`, zero pixel buffers), bounding 32 full 600-node epochs to `<= ~1.5 MiB`
    /// worst-case (`< 64 KiB` for typical 20–60 candidate windows) while deterministically evicting
    /// epochs older than the window.
    public static let defaultMaxRetainedEpochs: Int = 32

    enum EngineStorage: Sendable {
        case live(GenericAXRegistryEngine<LiveApplicationServicesAXBackend>)
        case test(GenericAXRegistryEngine<TestDriverAXBackend>)
    }

    private let executorQueue: DispatchSerialQueue
    let storage: EngineStorage

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    public init(
        maxRetainedEpochs: Int = AXElementRegistry.defaultMaxRetainedEpochs,
        clock: any PerceptionClock = SystemPerceptionClock(),
        liveCheckTimeoutSeconds: Float = 0.004,
        actionTimeoutSeconds: Float = 0.25
    ) {
        let queue = DispatchSerialQueue(
            label: "app.skydive.perception.ax-registry",
            qos: .userInteractive
        )
        queue.async {}
        self.executorQueue = queue
        ConcurrentLiveWindowFetch.prewarm()

        let backend = LiveApplicationServicesAXBackend()
        let engine = GenericAXRegistryEngine(
            backend: backend,
            clock: clock,
            maxRetainedEpochs: max(maxRetainedEpochs, 1),
            liveCheckTimeoutSeconds: max(liveCheckTimeoutSeconds, 0.001),
            actionTimeoutSeconds: max(actionTimeoutSeconds, 0.001)
        )
        self.storage = .live(engine)
    }

    public init(
        testDriver: any AXSnapshotTestDriving,
        clock: any PerceptionClock = SystemPerceptionClock(),
        maxRetainedEpochs: Int = AXElementRegistry.defaultMaxRetainedEpochs,
        liveCheckTimeoutSeconds: Float = 0.004,
        actionTimeoutSeconds: Float = 0.25
    ) {
        let queue = DispatchSerialQueue(
            label: "app.skydive.perception.ax-registry",
            qos: .userInteractive
        )
        queue.async {}
        self.executorQueue = queue
        ConcurrentLiveWindowFetch.prewarm()

        let backend = TestDriverAXBackend(driver: testDriver)
        let engine = GenericAXRegistryEngine(
            backend: backend,
            clock: clock,
            maxRetainedEpochs: max(maxRetainedEpochs, 1),
            liveCheckTimeoutSeconds: max(liveCheckTimeoutSeconds, 0.001),
            actionTimeoutSeconds: max(actionTimeoutSeconds, 0.001)
        )
        self.storage = .test(engine)
    }

    // MARK: - Epoch Introspection & Eviction

    public func retainedEpochs() -> Set<UInt64> {
        switch storage {
        case .live(let engine):
            return engine.retainedEpochs()
        case .test(let engine):
            return engine.retainedEpochs()
        }
    }

    public func registeredCandidateIDs(forEpoch epoch: UInt64) -> Set<String> {
        switch storage {
        case .live(let engine):
            return engine.registeredCandidateIDs(forEpoch: epoch)
        case .test(let engine):
            return engine.registeredCandidateIDs(forEpoch: epoch)
        }
    }

    public func registeredCandidateCount(forEpoch epoch: UInt64) -> Int {
        switch storage {
        case .live(let engine):
            return engine.registeredCandidateCount(forEpoch: epoch)
        case .test(let engine):
            return engine.registeredCandidateCount(forEpoch: epoch)
        }
    }

    public func contains(epoch: UInt64, candidateID: String) -> Bool {
        switch storage {
        case .live(let engine):
            return engine.contains(epoch: epoch, candidateID: candidateID)
        case .test(let engine):
            return engine.contains(epoch: epoch, candidateID: candidateID)
        }
    }

    public func evict(epoch: UInt64) {
        switch storage {
        case .live(let engine):
            engine.evict(epoch: epoch)
        case .test(let engine):
            engine.evict(epoch: epoch)
        }
    }

    public func evictEpochs(olderThan minimumRetainedEpoch: UInt64) {
        switch storage {
        case .live(let engine):
            engine.evictEpochs(olderThan: minimumRetainedEpoch)
        case .test(let engine):
            engine.evictEpochs(olderThan: minimumRetainedEpoch)
        }
    }

    public func evictAll() {
        switch storage {
        case .live(let engine):
            engine.evictAll()
        case .test(let engine):
            engine.evictAll()
        }
    }

    // MARK: - AXActionPerforming Conformance & Manual Accessibility Helper

    nonisolated public func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState? {
        switch storage {
        case .live(let engine):
            return engine.liveElementState(epoch: epoch, candidateID: candidateID)
        case .test(let engine):
            return engine.liveElementState(epoch: epoch, candidateID: candidateID)
        }
    }

    nonisolated public func liveWindowState(windowID: UInt32, ownerPID: Int32) async -> AXLiveWindowState? {
        switch storage {
        case .live(let engine):
            return engine.liveWindowState(windowID: windowID, ownerPID: ownerPID)
        case .test(let engine):
            return engine.liveWindowState(windowID: windowID, ownerPID: ownerPID)
        }
    }

    /// Bounded (`0.04 s` default), non-fatal `AXManualAccessibility = true` helper for dormant
    /// Electron/Chromium trees (`DESIGN.md` §4.2; `M2_PLAN.md` §7.1 #1).
    @discardableResult
    public func probeManualAccessibility(
        pid: Int32,
        timeoutSeconds: Float = AXElementRegistry.defaultManualAccessibilityTimeoutSeconds
    ) -> Bool {
        switch storage {
        case .live(let engine):
            return engine.probeManualAccessibility(pid: pid, timeoutSeconds: timeoutSeconds)
        case .test(let engine):
            return engine.probeManualAccessibility(pid: pid, timeoutSeconds: timeoutSeconds)
        }
    }

    public func performPress(epoch: UInt64, candidateID: String) async -> Bool {
        switch storage {
        case .live(let engine):
            return engine.performPress(epoch: epoch, candidateID: candidateID)
        case .test(let engine):
            return engine.performPress(epoch: epoch, candidateID: candidateID)
        }
    }

    public func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool {
        switch storage {
        case .live(let engine):
            return engine.setValue(text, epoch: epoch, candidateID: candidateID)
        case .test(let engine):
            return engine.setValue(text, epoch: epoch, candidateID: candidateID)
        }
    }

    public func focusElement(epoch: UInt64, candidateID: String) async -> Bool {
        switch storage {
        case .live(let engine):
            return engine.focusElement(epoch: epoch, candidateID: candidateID)
        case .test(let engine):
            return engine.focusElement(epoch: epoch, candidateID: candidateID)
        }
    }
}

// MARK: - Internal Actor-Confined Backend Abstraction

struct AXBackendRootCollection<Handle: Hashable> {
    var focusedWindow: Handle?
    var mainWindow: Handle?
    var windows: [Handle]
    var menuBar: Handle?
    var extrasMenuBar: Handle?
    var children: [Handle]
}

struct AXBackendInspectedNode<Handle: Hashable> {
    var role: String
    var subrole: String?
    var title: String?
    var descriptionText: String?
    var valuePreview: String?
    var placeholderValue: String?
    var enabled: Bool
    var focused: Bool
    var selected: Bool
    var screenRectPt: CGRect?
    var windowNumber: UInt32?
    var visibleChildren: [Handle]
    var children: [Handle]
}

protocol ActorConfinedAXBackend: Sendable {
    associatedtype Handle: Hashable & Sendable

    func currentProcessID() -> Int32
    func activeDisplayBoundsQuartzPt() -> [CGRect]
    func frontmostApplication(
        excludePID: Int32?,
        onScreenWindows: [AXOnScreenWindowDescriptor]
    ) -> AXFrontmostApplicationDescriptor?
    func onScreenWindows() -> [AXOnScreenWindowDescriptor]
    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor]
    func createApplicationElement(pid: Int32) -> Handle?
    func setMessagingTimeout(_ element: Handle, timeoutSeconds: Float) -> Result<Void, AXIPCError>
    func copyRoots(
        appElement: Handle,
        pid: Int32,
        timeoutSeconds: Float
    ) -> Result<AXBackendRootCollection<Handle>, AXIPCError>
    func inspectNode(
        _ element: Handle,
        timeoutSeconds: Float
    ) -> Result<AXBackendInspectedNode<Handle>, AXIPCError>
    func copyLiveRectAndWindow(
        _ element: Handle,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError>
    func copyLiveRectAndOnScreenWindows(
        _ element: Handle,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<(AXLiveRectAndWindow, [AXOnScreenWindowDescriptor]), AXIPCError>
    func setManualAccessibility(
        _ appElement: Handle,
        enabled: Bool,
        timeoutSeconds: Float
    ) -> Result<Void, AXIPCError>
    func performPress(_ element: Handle, timeoutSeconds: Float) -> Bool
    func setValue(_ element: Handle, text: String, timeoutSeconds: Float) -> Bool
    func setFocused(_ element: Handle, focused: Bool, timeoutSeconds: Float) -> Bool
}

// MARK: - Bounded Concurrent WindowServer Z-Order + AX Rect Fetcher

enum ConcurrentLiveWindowFetch {
    static let queue: DispatchQueue = {
        let q = DispatchQueue(
            label: "app.skydive.perception.live-window-zorder",
            qos: .userInteractive,
            attributes: .concurrent
        )
        q.async {}
        return q
    }()

    private final class ResultBox: @unchecked Sendable {
        var windows: [AXOnScreenWindowDescriptor] = []
    }

    static func prewarm() {
        _ = queue
    }

    static func runInParallel<R>(
        timeoutSeconds: Float,
        windowFetch: @escaping @Sendable () -> [AXOnScreenWindowDescriptor],
        rectFetch: () -> Result<R, AXIPCError>
    ) -> Result<(R, [AXOnScreenWindowDescriptor]), AXIPCError> {
        let box = ResultBox()
        let group = DispatchGroup()
        group.enter()
        queue.async {
            box.windows = windowFetch()
            group.leave()
        }

        let rectResult = rectFetch()
        switch rectResult {
        case .failure(let err):
            return .failure(err)
        case .success(let liveInfo):
            let waitNs = max(1_000_000, Int((Double(timeoutSeconds) * 1_000_000_000.0).rounded()))
            guard group.wait(timeout: .now() + .nanoseconds(waitNs)) == .success else {
                return .failure(.ipcTimeout)
            }
            return .success((liveInfo, box.windows))
        }
    }
}

// MARK: - Lock-Backed Epoch Entry Table & Generic Registry Engine

final class AXEpochEntryTable<Entry: Sendable>: Sendable {
    private struct State: Sendable {
        var entriesByEpoch: [UInt64: [String: Entry]] = [:]
        var epochOrder: [UInt64] = []
    }

    private let maxRetainedEpochs: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(maxRetainedEpochs: Int) {
        self.maxRetainedEpochs = max(maxRetainedEpochs, 1)
    }

    func retainedEpochs() -> Set<UInt64> {
        state.withLock { Set($0.entriesByEpoch.keys) }
    }

    func registeredCandidateIDs(forEpoch epoch: UInt64) -> Set<String> {
        state.withLock { state in
            guard let table = state.entriesByEpoch[epoch] else { return [] }
            return Set(table.keys)
        }
    }

    func registeredCandidateCount(forEpoch epoch: UInt64) -> Int {
        state.withLock { $0.entriesByEpoch[epoch]?.count ?? 0 }
    }

    func contains(epoch: UInt64, candidateID: String) -> Bool {
        state.withLock { $0.entriesByEpoch[epoch]?[candidateID] != nil }
    }

    func lookup(epoch: UInt64, candidateID: String) -> Entry? {
        state.withLock { $0.entriesByEpoch[epoch]?[candidateID] }
    }

    func beginEpoch(_ epoch: UInt64) {
        let discarded: ([[String: Entry]], [UInt64: [String: Entry]]?) = state.withLock { state in
            var removed: [[String: Entry]] = []
            var removedAll: [UInt64: [String: Entry]]?
            if let existing = state.entriesByEpoch.removeValue(forKey: epoch) {
                removed.append(existing)
            }
            state.epochOrder.removeAll { $0 == epoch }

            // Evict older epochs automatically when maxRetainedEpochs is exceeded.
            let allowedPreviousCount = max(0, maxRetainedEpochs - 1)
            if allowedPreviousCount == 0 {
                removedAll = state.entriesByEpoch
                state.entriesByEpoch = [:]
                state.epochOrder.removeAll(keepingCapacity: true)
            } else {
                // Always evict any out-of-order epochs strictly older than the oldest retained slot.
                while state.epochOrder.count > allowedPreviousCount {
                    let evicted = state.epochOrder.removeFirst()
                    if let old = state.entriesByEpoch.removeValue(forKey: evicted) {
                        removed.append(old)
                    }
                }
            }

            state.entriesByEpoch[epoch] = [:]
            if let last = state.epochOrder.last, epoch < last {
                let insertIndex = state.epochOrder.firstIndex(where: { $0 > epoch }) ?? state.epochOrder.endIndex
                state.epochOrder.insert(epoch, at: insertIndex)
            } else {
                state.epochOrder.append(epoch)
            }
            return (removed, removedAll)
        }
        _ = discarded
    }

    func registerEntry(
        epoch: UInt64,
        candidateID: String,
        entry: Entry
    ) {
        let replaced: Entry? = state.withLock { state in
            state.entriesByEpoch[epoch, default: [:]].updateValue(entry, forKey: candidateID)
        }
        _ = replaced
    }

    func evict(epoch: UInt64) {
        let removed: [String: Entry]? = state.withLock { state in
            state.epochOrder.removeAll { $0 == epoch }
            return state.entriesByEpoch.removeValue(forKey: epoch)
        }
        _ = removed
    }

    func evictEpochs(olderThan minimumRetainedEpoch: UInt64) {
        let discarded: [[String: Entry]] = state.withLock { state in
            let expired = state.entriesByEpoch.keys.filter { $0 < minimumRetainedEpoch }
            var removed: [[String: Entry]] = []
            removed.reserveCapacity(expired.count)
            for key in expired {
                if let old = state.entriesByEpoch.removeValue(forKey: key) {
                    removed.append(old)
                }
            }
            state.epochOrder.removeAll { $0 < minimumRetainedEpoch }
            return removed
        }
        _ = discarded
    }

    func evictAll() {
        let removed: [UInt64: [String: Entry]] = state.withLock { state in
            let old = state.entriesByEpoch
            state.entriesByEpoch = [:]
            state.epochOrder.removeAll()
            return old
        }
        _ = removed
    }
}

struct GenericAXRegistryEngine<Backend: ActorConfinedAXBackend>: Sendable {
    struct RegisteredEntry: Sendable {
        var handle: Backend.Handle
        var pid: Int32
        var windowID: UInt32
        var isOverlaySubtree: Bool
    }

    let backend: Backend
    let clock: any PerceptionClock
    let maxRetainedEpochs: Int
    let liveCheckTimeoutSeconds: Float
    let actionTimeoutSeconds: Float
    private let table: AXEpochEntryTable<RegisteredEntry>

    init(
        backend: Backend,
        clock: any PerceptionClock,
        maxRetainedEpochs: Int,
        liveCheckTimeoutSeconds: Float,
        actionTimeoutSeconds: Float
    ) {
        let clampedEpochs = max(maxRetainedEpochs, 1)
        self.backend = backend
        self.clock = clock
        self.maxRetainedEpochs = clampedEpochs
        self.liveCheckTimeoutSeconds = liveCheckTimeoutSeconds
        self.actionTimeoutSeconds = actionTimeoutSeconds
        self.table = AXEpochEntryTable(maxRetainedEpochs: clampedEpochs)
    }

    func retainedEpochs() -> Set<UInt64> {
        table.retainedEpochs()
    }

    func registeredCandidateIDs(forEpoch epoch: UInt64) -> Set<String> {
        table.registeredCandidateIDs(forEpoch: epoch)
    }

    func registeredCandidateCount(forEpoch epoch: UInt64) -> Int {
        table.registeredCandidateCount(forEpoch: epoch)
    }

    func contains(epoch: UInt64, candidateID: String) -> Bool {
        table.contains(epoch: epoch, candidateID: candidateID)
    }

    func beginEpoch(_ epoch: UInt64) {
        table.beginEpoch(epoch)
    }

    func registerEntry(
        epoch: UInt64,
        candidateID: String,
        entry: RegisteredEntry
    ) {
        table.registerEntry(epoch: epoch, candidateID: candidateID, entry: entry)
    }

    func evict(epoch: UInt64) {
        table.evict(epoch: epoch)
    }

    func evictEpochs(olderThan minimumRetainedEpoch: UInt64) {
        table.evictEpochs(olderThan: minimumRetainedEpoch)
    }

    func evictAll() {
        table.evictAll()
    }

    private static func isNonOccludingFullDisplaySystemOrOverlayBackdrop(
        _ window: AXOnScreenWindowDescriptor,
        displayBounds: [CGRect]
    ) -> Bool {
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))             // 20
        let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow)) // 1000
        guard window.layer >= dockLayer, window.layer < screenSaverLayer else {
            return false
        }
        return displayBounds.contains { display in
            display.width > 0 && display.height > 0
                && abs(window.boundsQuartzPt.minX - display.minX) <= 4.0
                && abs(window.boundsQuartzPt.minY - display.minY) <= 4.0
                && window.boundsQuartzPt.width >= display.width - 4.0
                && window.boundsQuartzPt.height >= display.height - 4.0
        }
    }

    func liveElementState(epoch: UInt64, candidateID: String) -> AXLiveElementState? {
        guard let entry = table.lookup(epoch: epoch, candidateID: candidateID) else {
            return nil
        }

        guard case .success(let (liveInfo, initialQueriedWindows)) = backend.copyLiveRectAndOnScreenWindows(
            entry.handle,
            knownWindowID: entry.windowID,
            timeoutSeconds: liveCheckTimeoutSeconds
        ) else {
            return nil
        }

        let rect = liveInfo.screenRectPt
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else {
            return nil
        }

        let selfPID = backend.currentProcessID()
        let resolvedWindowID: UInt32
        if let liveWindow = liveInfo.windowNumber, liveWindow > 0 {
            resolvedWindowID = liveWindow
        } else {
            resolvedWindowID = entry.windowID
        }

        let cursorCeilingLayer = Int(CGWindowLevelForKey(.cursorWindow))
        func filterRelevant(_ sourceWindows: [AXOnScreenWindowDescriptor]) -> [AXOnScreenWindowDescriptor] {
            sourceWindows.filter { win in
                win.ownerPID != selfPID
                    && win.alpha > 0.01
                    && win.layer >= 0
                    && win.layer < cursorCeilingLayer
                    && win.boundsQuartzPt.width > 0
                    && win.boundsQuartzPt.height > 0
            }
        }

        var queriedWindows: [AXOnScreenWindowDescriptor]
        var cachedFullWindowsApplied: Bool
        if resolvedWindowID == entry.windowID {
            queriedWindows = initialQueriedWindows
            cachedFullWindowsApplied = (resolvedWindowID == 0)
        } else {
            queriedWindows = backend.onScreenWindowsForLiveGuard(relativeToWindowID: resolvedWindowID)
            cachedFullWindowsApplied = (resolvedWindowID == 0)
        }
        var relevantWindows = filterRelevant(queriedWindows)

        func ensureFullRelevantWindowsLoaded() {
            guard !cachedFullWindowsApplied else {
                return
            }
            queriedWindows = backend.onScreenWindowsForLiveGuard(relativeToWindowID: 0)
            relevantWindows = filterRelevant(queriedWindows)
            cachedFullWindowsApplied = true
        }

        var cachedIsTargetFrontmost: Bool?
        func isTargetAppFrontmost() -> Bool {
            if let cached = cachedIsTargetFrontmost {
                return cached
            }
            ensureFullRelevantWindowsLoaded()
            let frontmostApp = backend.frontmostApplication(
                excludePID: selfPID,
                onScreenWindows: queriedWindows
            )
            let matched = (frontmostApp?.pid == entry.pid)
            cachedIsTargetFrontmost = matched
            return matched
        }

        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))               // 20
        let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow)) // 1000
        var cachedDisplayBounds: [CGRect]?
        func activeDisplayBounds() -> [CGRect] {
            if let cached = cachedDisplayBounds {
                return cached
            }
            let loaded = backend.activeDisplayBoundsQuartzPt()
            cachedDisplayBounds = loaded
            return loaded
        }

        let isFrontmost: Bool
        if resolvedWindowID != 0 {
            if let targetIndex = relevantWindows.firstIndex(where: { $0.windowID == resolvedWindowID }) {
                let windowsAhead = relevantWindows[0..<targetIndex]
                let obscuredByFrontWindow = windowsAhead.contains { ahead in
                    if entry.isOverlaySubtree && ahead.ownerPID == entry.pid {
                        return false
                    }
                    if ahead.layer >= dockLayer,
                       ahead.layer < screenSaverLayer,
                       Self.isNonOccludingFullDisplaySystemOrOverlayBackdrop(
                           ahead,
                           displayBounds: activeDisplayBounds()
                       ) {
                        return false
                    }
                    return ahead.boundsQuartzPt.intersects(rect)
                }
                if obscuredByFrontWindow {
                    isFrontmost = false
                } else {
                    let hasOtherAppNormalWindowAhead = windowsAhead.contains { ahead in
                        ahead.layer == 0 && ahead.ownerPID != entry.pid
                    }
                    isFrontmost = hasOtherAppNormalWindowAhead ? isTargetAppFrontmost() : true
                }
            } else if entry.isOverlaySubtree && isTargetAppFrontmost() {
                let obscuredByOtherApp = relevantWindows.contains { win in
                    win.ownerPID != entry.pid && win.layer == 0 && win.boundsQuartzPt.intersects(rect)
                }
                isFrontmost = !obscuredByOtherApp
            } else {
                isFrontmost = false
            }
        } else if entry.isOverlaySubtree {
            isFrontmost = isTargetAppFrontmost()
        } else {
            let targetTopIndex = relevantWindows.firstIndex { $0.ownerPID == entry.pid }
            if let targetTopIndex {
                let windowsAhead = relevantWindows[0..<targetTopIndex]
                let obscured = windowsAhead.contains { ahead in
                    guard ahead.ownerPID != entry.pid else {
                        return false
                    }
                    if ahead.layer >= dockLayer,
                       ahead.layer < screenSaverLayer,
                       Self.isNonOccludingFullDisplaySystemOrOverlayBackdrop(
                           ahead,
                           displayBounds: activeDisplayBounds()
                       ) {
                        return false
                    }
                    return ahead.boundsQuartzPt.intersects(rect)
                }
                isFrontmost = !obscured && isTargetAppFrontmost()
            } else {
                isFrontmost = isTargetAppFrontmost()
            }
        }

        return AXLiveElementState(
            windowID: resolvedWindowID,
            isFrontmostLayer: isFrontmost,
            screenRectPt: rect
        )
    }

    func liveWindowState(windowID: UInt32, ownerPID: Int32) -> AXLiveWindowState? {
        guard windowID > 0, ownerPID > 0 else {
            return nil
        }

        let selfPID = backend.currentProcessID()
        let cursorCeilingLayer = Int(CGWindowLevelForKey(.cursorWindow))
        func filterRelevant(_ sourceWindows: [AXOnScreenWindowDescriptor]) -> [AXOnScreenWindowDescriptor] {
            sourceWindows.filter { win in
                win.ownerPID != selfPID
                    && win.alpha > 0.01
                    && win.layer >= 0
                    && win.layer < cursorCeilingLayer
                    && win.boundsQuartzPt.origin.x.isFinite
                    && win.boundsQuartzPt.origin.y.isFinite
                    && win.boundsQuartzPt.width.isFinite
                    && win.boundsQuartzPt.height.isFinite
                    && win.boundsQuartzPt.width > 0
                    && win.boundsQuartzPt.height > 0
            }
        }

        var queriedWindows = backend.onScreenWindowsForLiveGuard(relativeToWindowID: windowID)
        var relevantWindows = filterRelevant(queriedWindows)

        guard let targetIndex = relevantWindows.firstIndex(where: {
            $0.windowID == windowID && $0.ownerPID == ownerPID
        }) else {
            return nil
        }

        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))               // 20
        let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow)) // 1000
        var cachedDisplayBounds: [CGRect]?
        func activeDisplayBounds() -> [CGRect] {
            if let cached = cachedDisplayBounds {
                return cached
            }
            let loaded = backend.activeDisplayBoundsQuartzPt()
            cachedDisplayBounds = loaded
            return loaded
        }

        let targetWindow = relevantWindows[targetIndex]
        let windowsAhead = relevantWindows[0..<targetIndex]
        let obscuredByFrontWindow = windowsAhead.contains { ahead in
            if ahead.layer >= dockLayer,
               ahead.layer < screenSaverLayer,
               Self.isNonOccludingFullDisplaySystemOrOverlayBackdrop(
                   ahead,
                   displayBounds: activeDisplayBounds()
               ) {
                return false
            }
            return ahead.boundsQuartzPt.intersects(targetWindow.boundsQuartzPt)
        }

        let isFrontmost: Bool
        if obscuredByFrontWindow {
            isFrontmost = false
        } else {
            let hasOtherAppNormalWindowAhead = windowsAhead.contains { ahead in
                ahead.layer == 0 && ahead.ownerPID != ownerPID
            }
            if hasOtherAppNormalWindowAhead {
                queriedWindows = backend.onScreenWindowsForLiveGuard(relativeToWindowID: 0)
                relevantWindows = filterRelevant(queriedWindows)
                let frontmostApp = backend.frontmostApplication(
                    excludePID: selfPID,
                    onScreenWindows: queriedWindows
                )
                isFrontmost = (frontmostApp?.pid == ownerPID)
            } else {
                isFrontmost = true
            }
        }

        return AXLiveWindowState(
            windowID: windowID,
            ownerPID: ownerPID,
            isFrontmostLayer: isFrontmost,
            boundsQuartzPt: targetWindow.boundsQuartzPt
        )
    }

    func probeManualAccessibility(pid: Int32, timeoutSeconds: Float) -> Bool {
        guard pid > 0,
              let appElement = backend.createApplicationElement(pid: pid) else {
            return false
        }
        let clampedTimeout = min(
            AXElementRegistry.defaultManualAccessibilityTimeoutSeconds,
            max(0.001, timeoutSeconds)
        )
        if case .failure(let timeoutErr) = backend.setMessagingTimeout(
            appElement,
            timeoutSeconds: clampedTimeout
        ), timeoutErr == .apiDisabled {
            return false
        }
        if case .success = backend.setManualAccessibility(
            appElement,
            enabled: true,
            timeoutSeconds: clampedTimeout
        ) {
            return true
        }
        return false
    }

    func performPress(epoch: UInt64, candidateID: String) -> Bool {
        guard let entry = table.lookup(epoch: epoch, candidateID: candidateID) else {
            return false
        }
        return backend.performPress(entry.handle, timeoutSeconds: actionTimeoutSeconds)
    }

    func setValue(_ text: String, epoch: UInt64, candidateID: String) -> Bool {
        guard let entry = table.lookup(epoch: epoch, candidateID: candidateID) else {
            return false
        }
        return backend.setValue(entry.handle, text: text, timeoutSeconds: actionTimeoutSeconds)
    }

    func focusElement(epoch: UInt64, candidateID: String) -> Bool {
        guard let entry = table.lookup(epoch: epoch, candidateID: candidateID) else {
            return false
        }
        return backend.setFocused(entry.handle, focused: true, timeoutSeconds: actionTimeoutSeconds)
    }
}

// MARK: - Test Driver Adapter

struct TestDriverAXBackend: ActorConfinedAXBackend {
    typealias Handle = String

    let driver: any AXSnapshotTestDriving

    func currentProcessID() -> Int32 {
        driver.currentProcessID()
    }

    func activeDisplayBoundsQuartzPt() -> [CGRect] {
        driver.activeDisplayBoundsQuartzPt()
    }

    func frontmostApplication(
        excludePID: Int32?,
        onScreenWindows: [AXOnScreenWindowDescriptor]
    ) -> AXFrontmostApplicationDescriptor? {
        driver.frontmostApplication(excludePID: excludePID)
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] {
        driver.onScreenWindows()
    }

    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor] {
        driver.onScreenWindowsForLiveGuard(relativeToWindowID: relativeToWindowID)
    }

    func createApplicationElement(pid: Int32) -> String? {
        driver.createApplicationElement(pid: pid)
    }

    func setMessagingTimeout(_ element: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        driver.setMessagingTimeout(nodeID: element, timeoutSeconds: timeoutSeconds)
    }

    func copyRoots(
        appElement: String,
        pid: Int32,
        timeoutSeconds: Float
    ) -> Result<AXBackendRootCollection<String>, AXIPCError> {
        driver.copyRoots(appNodeID: appElement, pid: pid, timeoutSeconds: timeoutSeconds).map { snapshot in
            AXBackendRootCollection(
                focusedWindow: snapshot.focusedWindow,
                mainWindow: snapshot.mainWindow,
                windows: snapshot.windows,
                menuBar: snapshot.menuBar,
                extrasMenuBar: snapshot.extrasMenuBar,
                children: snapshot.children
            )
        }
    }

    func inspectNode(
        _ element: String,
        timeoutSeconds: Float
    ) -> Result<AXBackendInspectedNode<String>, AXIPCError> {
        driver.inspectNode(nodeID: element, timeoutSeconds: timeoutSeconds).map { node in
            AXBackendInspectedNode(
                role: node.role,
                subrole: node.subrole,
                title: node.title,
                descriptionText: node.descriptionText,
                valuePreview: node.valuePreview,
                placeholderValue: node.placeholderValue,
                enabled: node.enabled,
                focused: node.focused,
                selected: node.selected,
                screenRectPt: node.screenRectPt,
                windowNumber: node.windowNumber,
                visibleChildren: node.visibleChildren,
                children: node.children
            )
        }
    }

    func copyLiveRectAndWindow(
        _ element: String,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError> {
        driver.copyLiveRectAndWindow(
            nodeID: element,
            knownWindowID: knownWindowID,
            timeoutSeconds: timeoutSeconds
        )
    }

    func copyLiveRectAndOnScreenWindows(
        _ element: String,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<(AXLiveRectAndWindow, [AXOnScreenWindowDescriptor]), AXIPCError> {
        if driver.runsLiveWindowQueryConcurrently && knownWindowID > 0 {
            let capturedDriver = driver
            return ConcurrentLiveWindowFetch.runInParallel(
                timeoutSeconds: timeoutSeconds,
                windowFetch: {
                    capturedDriver.onScreenWindowsForLiveGuard(relativeToWindowID: knownWindowID)
                },
                rectFetch: {
                    capturedDriver.copyLiveRectAndWindow(
                        nodeID: element,
                        knownWindowID: knownWindowID,
                        timeoutSeconds: timeoutSeconds
                    )
                }
            )
        }

        switch copyLiveRectAndWindow(
            element,
            knownWindowID: knownWindowID,
            timeoutSeconds: timeoutSeconds
        ) {
        case .failure(let err):
            return .failure(err)
        case .success(let liveInfo):
            let resolvedWindowID: UInt32
            if let liveWin = liveInfo.windowNumber, liveWin > 0 {
                resolvedWindowID = liveWin
            } else {
                resolvedWindowID = knownWindowID
            }
            let windows = onScreenWindowsForLiveGuard(relativeToWindowID: resolvedWindowID)
            return .success((liveInfo, windows))
        }
    }

    func performPress(_ element: String, timeoutSeconds: Float) -> Bool {
        driver.performPress(nodeID: element, timeoutSeconds: timeoutSeconds)
    }

    func setManualAccessibility(
        _ appElement: String,
        enabled: Bool,
        timeoutSeconds: Float
    ) -> Result<Void, AXIPCError> {
        driver.setManualAccessibility(
            appNodeID: appElement,
            enabled: enabled,
            timeoutSeconds: timeoutSeconds
        )
    }

    func setValue(_ element: String, text: String, timeoutSeconds: Float) -> Bool {
        driver.setValue(nodeID: element, text: text, timeoutSeconds: timeoutSeconds)
    }

    func setFocused(_ element: String, focused: Bool, timeoutSeconds: Float) -> Bool {
        driver.setFocused(nodeID: element, focused: focused, timeoutSeconds: timeoutSeconds)
    }
}

// MARK: - Live ApplicationServices Backend (Non-Sendable AXUIElement Confined Inside Actor)

struct LiveAXHandle: Hashable, @unchecked Sendable {
    let element: AXUIElement

    static func == (lhs: LiveAXHandle, rhs: LiveAXHandle) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }
}

private final class LiveActiveDisplayBoundsCache: Sendable {
    static let shared = LiveActiveDisplayBoundsCache()

    private static let callbackRegistration: Void = {
        let callback: CGDisplayReconfigurationCallBack = { _, _, _ in
            LiveActiveDisplayBoundsCache.shared.invalidate()
        }
        _ = CGDisplayRegisterReconfigurationCallback(callback, nil)
    }()

    private let cachedBounds = OSAllocatedUnfairLock<[CGRect]?>(initialState: nil)

    private init() {}

    func prewarm() {
        _ = Self.callbackRegistration
        _ = activeDisplayBoundsQuartzPt()
    }

    func invalidate() {
        cachedBounds.withLock { $0 = nil }
    }

    func activeDisplayBoundsQuartzPt() -> [CGRect] {
        _ = Self.callbackRegistration
        if let existing = cachedBounds.withLock({ $0 }), !existing.isEmpty {
            return existing
        }
        let queried = Self.queryActiveDisplayBoundsQuartzPt()
        cachedBounds.withLock { slot in
            if slot == nil {
                slot = queried
            }
        }
        return queried
    }

    private static func queryActiveDisplayBoundsQuartzPt() -> [CGRect] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return [CGDisplayBounds(CGMainDisplayID())]
        }
        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &activeIDs, &displayCount) == .success, displayCount > 0 else {
            return [CGDisplayBounds(CGMainDisplayID())]
        }
        var results: [CGRect] = []
        results.reserveCapacity(Int(displayCount))
        for index in 0..<Int(displayCount) {
            let bounds = CGDisplayBounds(activeIDs[index])
            if bounds.origin.x.isFinite, bounds.origin.y.isFinite,
               bounds.width.isFinite, bounds.height.isFinite,
               bounds.width > 0, bounds.height > 0 {
                results.append(bounds)
            }
        }
        return results.isEmpty ? [CGDisplayBounds(CGMainDisplayID())] : results
    }
}

struct LiveApplicationServicesAXBackend: ActorConfinedAXBackend, @unchecked Sendable {
    typealias Handle = LiveAXHandle

    private static let cachedSelfPID: Int32 = Darwin.getpid()
    private static let windowNumberAttribute = "AXWindowNumber"

    private static let appRootAttributeNames: [String] = [
        kAXFocusedWindowAttribute,
        kAXMainWindowAttribute,
        kAXWindowsAttribute,
        kAXMenuBarAttribute,
        kAXExtrasMenuBarAttribute,
        kAXChildrenAttribute
    ]

    private static let nodeAttributeNames: [String] = [
        kAXRoleAttribute,             // 0
        kAXSubroleAttribute,          // 1
        kAXTitleAttribute,            // 2
        kAXDescriptionAttribute,      // 3
        kAXValueAttribute,            // 4
        kAXPlaceholderValueAttribute, // 5
        kAXEnabledAttribute,          // 6
        kAXFocusedAttribute,          // 7
        kAXSelectedAttribute,         // 8
        kAXPositionAttribute,         // 9
        kAXSizeAttribute,             // 10
        windowNumberAttribute,        // 11
        kAXVisibleChildrenAttribute,  // 12
        kAXChildrenAttribute          // 13
    ]

    private let livePositionAndSizeAttributesCF: CFArray = [
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString
    ] as CFArray

    private let liveRectAndWindowAttributesCF: CFArray = [
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
        LiveApplicationServicesAXBackend.windowNumberAttribute as CFString
    ] as CFArray

    init() {
        ConcurrentLiveWindowFetch.prewarm()
        LiveActiveDisplayBoundsCache.shared.prewarm()
    }

    func currentProcessID() -> Int32 {
        Self.cachedSelfPID
    }

    func activeDisplayBoundsQuartzPt() -> [CGRect] {
        LiveActiveDisplayBoundsCache.shared.activeDisplayBoundsQuartzPt()
    }

    func frontmostApplication(
        excludePID: Int32?,
        onScreenWindows: [AXOnScreenWindowDescriptor]
    ) -> AXFrontmostApplicationDescriptor? {
        if let frontmost = NSWorkspace.shared.frontmostApplication {
            let pid = frontmost.processIdentifier
            if excludePID == nil || pid != excludePID {
                return AXFrontmostApplicationDescriptor(
                    pid: pid,
                    bundleID: frontmost.bundleIdentifier,
                    localizedName: frontmost.localizedName
                )
            }
        }

        // If Skydive itself currently holds frontmost status, fall back to the topmost regular app on screen.
        let floatingWindowCeiling = Int(CGWindowLevelForKey(.floatingWindow))
        for window in onScreenWindows where window.layer >= 0 && window.layer < floatingWindowCeiling {
            if let excludePID, window.ownerPID == excludePID {
                continue
            }
            if let candidateApp = NSRunningApplication(processIdentifier: window.ownerPID),
               candidateApp.activationPolicy == .regular {
                return AXFrontmostApplicationDescriptor(
                    pid: candidateApp.processIdentifier,
                    bundleID: candidateApp.bundleIdentifier,
                    localizedName: candidateApp.localizedName
                )
            }
        }

        return nil
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] {
        Self.parseWindowList(
            options: [.optionOnScreenOnly, .excludeDesktopElements],
            relativeToWindow: CGWindowID(0),
            includeTitles: true,
            requireExplicitOnScreenForWindowID: nil
        )
    }

    func onScreenWindowsForLiveGuard(relativeToWindowID: UInt32) -> [AXOnScreenWindowDescriptor] {
        Self.fetchWindowsForLiveGuard(relativeToWindowID: relativeToWindowID)
    }

    private static func fetchWindowsForLiveGuard(
        relativeToWindowID: UInt32
    ) -> [AXOnScreenWindowDescriptor] {
        guard relativeToWindowID > 0 else {
            return parseWindowList(
                options: [.optionOnScreenOnly, .excludeDesktopElements],
                relativeToWindow: CGWindowID(0),
                includeTitles: false,
                requireExplicitOnScreenForWindowID: nil
            )
        }
        return parseWindowList(
            options: [.optionOnScreenAboveWindow, .optionIncludingWindow, .excludeDesktopElements],
            relativeToWindow: CGWindowID(relativeToWindowID),
            includeTitles: false,
            requireExplicitOnScreenForWindowID: relativeToWindowID
        )
    }

    private static func parseWindowList(
        options: CGWindowListOption,
        relativeToWindow: CGWindowID,
        includeTitles: Bool,
        requireExplicitOnScreenForWindowID: UInt32?
    ) -> [AXOnScreenWindowDescriptor] {
        guard let rawList = CGWindowListCopyWindowInfo(options, relativeToWindow) else {
            return []
        }

        let nsArray = rawList as NSArray
        let count = nsArray.count
        guard count > 0 else {
            return []
        }

        var results: [AXOnScreenWindowDescriptor] = []
        results.reserveCapacity(count)

        for index in 0..<count {
            guard let dict = nsArray.object(at: index) as? NSDictionary else { continue }
            guard let windowNumber = (dict.object(forKey: kCGWindowNumber) as? NSNumber)?.uint32Value,
                  let ownerPID = (dict.object(forKey: kCGWindowOwnerPID) as? NSNumber)?.int32Value else {
                continue
            }
            if let requiredOnScreenID = requireExplicitOnScreenForWindowID,
               windowNumber == requiredOnScreenID {
                let isOnScreen = (dict.object(forKey: kCGWindowIsOnscreen) as? NSNumber)?.boolValue ?? false
                if !isOnScreen {
                    continue
                }
            }
            guard let boundsDict = dict.object(forKey: kCGWindowBounds) as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            let layer = (dict.object(forKey: kCGWindowLayer) as? NSNumber)?.intValue ?? 0
            let alpha = (dict.object(forKey: kCGWindowAlpha) as? NSNumber)?.doubleValue ?? 1.0
            let title: String? = includeTitles
                ? Self.nonEmptyString(dict.object(forKey: kCGWindowName) as? String)
                : nil
            results.append(
                AXOnScreenWindowDescriptor(
                    windowID: windowNumber,
                    ownerPID: ownerPID,
                    layer: layer,
                    alpha: alpha,
                    boundsQuartzPt: bounds,
                    title: title
                )
            )
        }

        return results
    }

    func createApplicationElement(pid: Int32) -> LiveAXHandle? {
        guard pid > 0 else { return nil }
        return LiveAXHandle(element: AXUIElementCreateApplication(pid))
    }

    func setMessagingTimeout(_ element: LiveAXHandle, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        let err = AXUIElementSetMessagingTimeout(element.element, timeoutSeconds)
        if err == .success {
            return .success(())
        }
        return .failure(Self.mapAXError(err))
    }

    func copyRoots(
        appElement: LiveAXHandle,
        pid: Int32,
        timeoutSeconds: Float
    ) -> Result<AXBackendRootCollection<LiveAXHandle>, AXIPCError> {
        _ = AXUIElementSetMessagingTimeout(appElement.element, timeoutSeconds)

        var valuesArray: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            appElement.element,
            Self.appRootAttributeNames as CFArray,
            [],
            &valuesArray
        )

        if err == .notImplemented {
            return copyRootsIndividually(appElement: appElement)
        }

        guard err == .success, let cfValues = valuesArray else {
            return .failure(Self.mapAXError(err))
        }

        let focusedWindow = Self.extractAXElement(Self.cfSlot(cfValues, at: 0))
        let mainWindow = Self.extractAXElement(Self.cfSlot(cfValues, at: 1))
        let windows = Self.extractAXElementArray(Self.cfSlot(cfValues, at: 2))
        let menuBar = Self.extractAXElement(Self.cfSlot(cfValues, at: 3))
        let extrasMenuBar = Self.extractAXElement(Self.cfSlot(cfValues, at: 4))
        let children = Self.extractAXElementArray(Self.cfSlot(cfValues, at: 5))

        return .success(
            AXBackendRootCollection(
                focusedWindow: focusedWindow,
                mainWindow: mainWindow,
                windows: windows,
                menuBar: menuBar,
                extrasMenuBar: extrasMenuBar,
                children: children
            )
        )
    }

    func inspectNode(
        _ element: LiveAXHandle,
        timeoutSeconds: Float
    ) -> Result<AXBackendInspectedNode<LiveAXHandle>, AXIPCError> {
        _ = AXUIElementSetMessagingTimeout(element.element, timeoutSeconds)

        var valuesArray: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element.element,
            Self.nodeAttributeNames as CFArray,
            [],
            &valuesArray
        )

        if err == .notImplemented {
            return inspectNodeIndividually(element)
        }

        guard err == .success, let cfValues = valuesArray else {
            return .failure(Self.mapAXError(err))
        }

        let role = Self.nonEmptyString(Self.cfSlot(cfValues, at: 0) as? String) ?? "AXUnknown"
        let subrole = Self.nonEmptyString(Self.cfSlot(cfValues, at: 1) as? String)
        let title = Self.nonEmptyString(Self.cfSlot(cfValues, at: 2) as? String)
        let descriptionText = Self.nonEmptyString(Self.cfSlot(cfValues, at: 3) as? String)
        let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let valuePreview = isSecure ? nil : Self.formatValuePreview(Self.cfSlot(cfValues, at: 4))
        let placeholderValue = Self.nonEmptyString(Self.cfSlot(cfValues, at: 5) as? String)
        let enabled = (Self.cfSlot(cfValues, at: 6) as? NSNumber)?.boolValue ?? true
        let focused = (Self.cfSlot(cfValues, at: 7) as? NSNumber)?.boolValue ?? false
        let selected = (Self.cfSlot(cfValues, at: 8) as? NSNumber)?.boolValue ?? false

        let screenRectPt: CGRect?
        if let position = Self.extractCGPoint(Self.cfSlot(cfValues, at: 9)),
           let size = Self.extractCGSize(Self.cfSlot(cfValues, at: 10)) {
            screenRectPt = CGRect(origin: position, size: size)
        } else {
            screenRectPt = nil
        }

        let windowNumber = Self.extractWindowNumber(Self.cfSlot(cfValues, at: 11))
        let visibleChildren = Self.extractAXElementArray(Self.cfSlot(cfValues, at: 12))
        let children = Self.extractAXElementArray(Self.cfSlot(cfValues, at: 13))

        return .success(
            AXBackendInspectedNode(
                role: role,
                subrole: subrole,
                title: title,
                descriptionText: descriptionText,
                valuePreview: valuePreview,
                placeholderValue: placeholderValue,
                enabled: enabled,
                focused: focused,
                selected: selected,
                screenRectPt: screenRectPt,
                windowNumber: windowNumber,
                visibleChildren: visibleChildren,
                children: children
            )
        )
    }

    func copyLiveRectAndWindow(
        _ element: LiveAXHandle,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<AXLiveRectAndWindow, AXIPCError> {
        _ = AXUIElementSetMessagingTimeout(element.element, timeoutSeconds)

        let queryWindowNumber = (knownWindowID == 0)
        let attributesCF: CFArray = queryWindowNumber
            ? liveRectAndWindowAttributesCF
            : livePositionAndSizeAttributesCF

        var valuesArray: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element.element,
            attributesCF,
            [],
            &valuesArray
        )

        if err == .notImplemented {
            return copyLiveRectAndWindowIndividually(
                element.element,
                queryWindowNumber: queryWindowNumber
            )
        }

        guard err == .success, let cfValues = valuesArray else {
            return .failure(Self.mapAXError(err))
        }

        guard let position = Self.extractCGPoint(Self.cfSlot(cfValues, at: 0)),
              let size = Self.extractCGSize(Self.cfSlot(cfValues, at: 1)) else {
            return .failure(.invalidElement)
        }

        let windowNumber: UInt32? = queryWindowNumber
            ? Self.extractWindowNumber(Self.cfSlot(cfValues, at: 2))
            : nil
        return .success(
            AXLiveRectAndWindow(
                screenRectPt: CGRect(origin: position, size: size),
                windowNumber: windowNumber
            )
        )
    }

    func copyLiveRectAndOnScreenWindows(
        _ element: LiveAXHandle,
        knownWindowID: UInt32,
        timeoutSeconds: Float
    ) -> Result<(AXLiveRectAndWindow, [AXOnScreenWindowDescriptor]), AXIPCError> {
        if knownWindowID > 0 {
            return ConcurrentLiveWindowFetch.runInParallel(
                timeoutSeconds: timeoutSeconds,
                windowFetch: {
                    Self.fetchWindowsForLiveGuard(relativeToWindowID: knownWindowID)
                },
                rectFetch: {
                    copyLiveRectAndWindow(
                        element,
                        knownWindowID: knownWindowID,
                        timeoutSeconds: timeoutSeconds
                    )
                }
            )
        }

        switch copyLiveRectAndWindow(
            element,
            knownWindowID: 0,
            timeoutSeconds: timeoutSeconds
        ) {
        case .failure(let err):
            return .failure(err)
        case .success(let liveInfo):
            let resolvedWindowID = liveInfo.windowNumber ?? 0
            let windows = Self.fetchWindowsForLiveGuard(relativeToWindowID: resolvedWindowID)
            return .success((liveInfo, windows))
        }
    }

    private func copyLiveRectAndWindowIndividually(
        _ element: AXUIElement,
        queryWindowNumber: Bool
    ) -> Result<AXLiveRectAndWindow, AXIPCError> {
        let posRes = Self.copySingleAttribute(element, attribute: kAXPositionAttribute)
        if case .failure(let err) = posRes {
            return .failure(err)
        }
        let sizeRes = Self.copySingleAttribute(element, attribute: kAXSizeAttribute)
        if case .failure(let err) = sizeRes {
            return .failure(err)
        }
        guard let pos = Self.extractCGPoint(posRes.optionalValue),
              let size = Self.extractCGSize(sizeRes.optionalValue) else {
            return .failure(.invalidElement)
        }
        let winNum: UInt32? = queryWindowNumber
            ? Self.extractWindowNumber(
                Self.copySingleAttribute(element, attribute: Self.windowNumberAttribute).optionalValue
            )
            : nil
        return .success(
            AXLiveRectAndWindow(
                screenRectPt: CGRect(origin: pos, size: size),
                windowNumber: winNum
            )
        )
    }

    func performPress(_ element: LiveAXHandle, timeoutSeconds: Float) -> Bool {
        _ = AXUIElementSetMessagingTimeout(element.element, timeoutSeconds)
        return AXUIElementPerformAction(element.element, kAXPressAction as CFString) == .success
    }

    func setManualAccessibility(
        _ appElement: LiveAXHandle,
        enabled: Bool,
        timeoutSeconds: Float
    ) -> Result<Void, AXIPCError> {
        _ = AXUIElementSetMessagingTimeout(appElement.element, timeoutSeconds)
        let boolValue: CFBoolean = enabled ? kCFBooleanTrue : kCFBooleanFalse
        let err = AXUIElementSetAttributeValue(
            appElement.element,
            AXElementRegistry.manualAccessibilityAttribute as CFString,
            boolValue
        )
        if err == .success {
            return .success(())
        }
        return .failure(Self.mapAXError(err))
    }

    func setValue(_ element: LiveAXHandle, text: String, timeoutSeconds: Float) -> Bool {
        _ = AXUIElementSetMessagingTimeout(element.element, timeoutSeconds)
        var isSettable = DarwinBoolean(false)
        let settableErr = AXUIElementIsAttributeSettable(
            element.element,
            kAXValueAttribute as CFString,
            &isSettable
        )
        if settableErr == .success, !isSettable.boolValue {
            return false
        }
        return AXUIElementSetAttributeValue(
            element.element,
            kAXValueAttribute as CFString,
            text as CFString
        ) == .success
    }

    func setFocused(_ element: LiveAXHandle, focused: Bool, timeoutSeconds: Float) -> Bool {
        _ = AXUIElementSetMessagingTimeout(element.element, timeoutSeconds)
        return AXUIElementSetAttributeValue(
            element.element,
            kAXFocusedAttribute as CFString,
            NSNumber(value: focused)
        ) == .success
    }

    // MARK: - Single-Attribute Fallback & CF Helpers

    private enum SingleAttributeOutcome {
        case value(CFTypeRef)
        case absent
        case failure(AXIPCError)

        var optionalValue: CFTypeRef? {
            if case .value(let raw) = self {
                return raw
            }
            return nil
        }
    }

    private func copyRootsIndividually(
        appElement: LiveAXHandle
    ) -> Result<AXBackendRootCollection<LiveAXHandle>, AXIPCError> {
        let focusedRes = Self.copySingleAttribute(appElement.element, attribute: kAXFocusedWindowAttribute)
        if case .failure(let ipcError) = focusedRes, ipcError == .ipcTimeout || ipcError == .apiDisabled {
            return .failure(ipcError)
        }
        let mainRes = Self.copySingleAttribute(appElement.element, attribute: kAXMainWindowAttribute)
        let windowsRes = Self.copySingleAttribute(appElement.element, attribute: kAXWindowsAttribute)
        if case .failure(let ipcError) = windowsRes, ipcError == .ipcTimeout || ipcError == .apiDisabled {
            return .failure(ipcError)
        }
        let menuBarRes = Self.copySingleAttribute(appElement.element, attribute: kAXMenuBarAttribute)
        let extrasRes = Self.copySingleAttribute(appElement.element, attribute: kAXExtrasMenuBarAttribute)
        let childrenRes = Self.copySingleAttribute(appElement.element, attribute: kAXChildrenAttribute)

        return .success(
            AXBackendRootCollection(
                focusedWindow: Self.extractAXElement(focusedRes.optionalValue),
                mainWindow: Self.extractAXElement(mainRes.optionalValue),
                windows: Self.extractAXElementArray(windowsRes.optionalValue),
                menuBar: Self.extractAXElement(menuBarRes.optionalValue),
                extrasMenuBar: Self.extractAXElement(extrasRes.optionalValue),
                children: Self.extractAXElementArray(childrenRes.optionalValue)
            )
        )
    }

    private func inspectNodeIndividually(
        _ element: LiveAXHandle
    ) -> Result<AXBackendInspectedNode<LiveAXHandle>, AXIPCError> {
        let roleRes = Self.copySingleAttribute(element.element, attribute: kAXRoleAttribute)
        if case .failure(let err) = roleRes,
           err == .ipcTimeout || err == .apiDisabled || err == .invalidElement {
            return .failure(err)
        }

        let role = Self.nonEmptyString(roleRes.optionalValue as? String) ?? "AXUnknown"
        let subrole = Self.nonEmptyString(
            Self.copySingleAttribute(element.element, attribute: kAXSubroleAttribute).optionalValue as? String
        )
        let title = Self.nonEmptyString(
            Self.copySingleAttribute(element.element, attribute: kAXTitleAttribute).optionalValue as? String
        )
        let desc = Self.nonEmptyString(
            Self.copySingleAttribute(element.element, attribute: kAXDescriptionAttribute).optionalValue as? String
        )
        let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let val = isSecure
            ? nil
            : Self.formatValuePreview(
                Self.copySingleAttribute(element.element, attribute: kAXValueAttribute).optionalValue
            )
        let placeholder = Self.nonEmptyString(
            Self.copySingleAttribute(element.element, attribute: kAXPlaceholderValueAttribute).optionalValue as? String
        )
        let enabled = (Self.copySingleAttribute(element.element, attribute: kAXEnabledAttribute).optionalValue as? NSNumber)?.boolValue ?? true
        let focused = (Self.copySingleAttribute(element.element, attribute: kAXFocusedAttribute).optionalValue as? NSNumber)?.boolValue ?? false
        let selected = (Self.copySingleAttribute(element.element, attribute: kAXSelectedAttribute).optionalValue as? NSNumber)?.boolValue ?? false
        let pos = Self.extractCGPoint(Self.copySingleAttribute(element.element, attribute: kAXPositionAttribute).optionalValue)
        let size = Self.extractCGSize(Self.copySingleAttribute(element.element, attribute: kAXSizeAttribute).optionalValue)
        let winNum = Self.extractWindowNumber(Self.copySingleAttribute(element.element, attribute: Self.windowNumberAttribute).optionalValue)
        let visChildren = Self.extractAXElementArray(Self.copySingleAttribute(element.element, attribute: kAXVisibleChildrenAttribute).optionalValue)
        let children = Self.extractAXElementArray(Self.copySingleAttribute(element.element, attribute: kAXChildrenAttribute).optionalValue)

        let rect: CGRect?
        if let pos, let size {
            rect = CGRect(origin: pos, size: size)
        } else {
            rect = nil
        }

        return .success(
            AXBackendInspectedNode(
                role: role,
                subrole: subrole,
                title: title,
                descriptionText: desc,
                valuePreview: val,
                placeholderValue: placeholder,
                enabled: enabled,
                focused: focused,
                selected: selected,
                screenRectPt: rect,
                windowNumber: winNum,
                visibleChildren: visChildren,
                children: children
            )
        )
    }

    private static func copySingleAttribute(
        _ element: AXUIElement,
        attribute: String
    ) -> SingleAttributeOutcome {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        switch err {
        case .success:
            if let value {
                if CFGetTypeID(value) == CFNullGetTypeID() {
                    return .absent
                }
                return .value(value)
            }
            return .absent
        case .attributeUnsupported, .noValue:
            return .absent
        default:
            return .failure(mapAXError(err))
        }
    }

    private static func mapAXError(_ error: AXError) -> AXIPCError {
        switch error {
        case .cannotComplete:
            return .ipcTimeout
        case .apiDisabled:
            return .apiDisabled
        case .invalidUIElement:
            return .invalidElement
        default:
            return .failure
        }
    }

    private static func cfSlot(_ array: CFArray, at index: Int) -> CFTypeRef? {
        guard index >= 0, index < CFArrayGetCount(array) else {
            return nil
        }
        guard let rawPtr = CFArrayGetValueAtIndex(array, index) else {
            return nil
        }
        let value = Unmanaged<AnyObject>.fromOpaque(rawPtr).takeUnretainedValue()
        if CFGetTypeID(value) == CFNullGetTypeID() {
            return nil
        }
        if CFGetTypeID(value) == AXValueGetTypeID() {
            let axVal = Unmanaged<AXValue>.fromOpaque(rawPtr).takeUnretainedValue()
            if AXValueGetType(axVal) == .axError {
                return nil
            }
        }
        return value
    }

    private static func extractCGPoint(_ value: CFTypeRef?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let rawPtr = Unmanaged.passUnretained(value).toOpaque()
        let axVal = Unmanaged<AXValue>.fromOpaque(rawPtr).takeUnretainedValue()
        guard AXValueGetType(axVal) == .cgPoint else {
            return nil
        }
        var point = CGPoint.zero
        guard AXValueGetValue(axVal, .cgPoint, &point),
              point.x.isFinite, point.y.isFinite else {
            return nil
        }
        return point
    }

    private static func extractCGSize(_ value: CFTypeRef?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let rawPtr = Unmanaged.passUnretained(value).toOpaque()
        let axVal = Unmanaged<AXValue>.fromOpaque(rawPtr).takeUnretainedValue()
        guard AXValueGetType(axVal) == .cgSize else {
            return nil
        }
        var size = CGSize.zero
        guard AXValueGetValue(axVal, .cgSize, &size),
              size.width.isFinite, size.height.isFinite else {
            return nil
        }
        return size
    }

    private static func extractWindowNumber(_ value: CFTypeRef?) -> UInt32? {
        guard let number = value as? NSNumber else {
            return nil
        }
        let intVal = number.int64Value
        guard intVal > 0, intVal <= Int64(UInt32.max) else {
            return nil
        }
        return UInt32(intVal)
    }

    private static func extractAXElement(_ value: CFTypeRef?) -> LiveAXHandle? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        let rawPtr = Unmanaged.passUnretained(value).toOpaque()
        let elem = Unmanaged<AXUIElement>.fromOpaque(rawPtr).takeUnretainedValue()
        return LiveAXHandle(element: elem)
    }

    private static func extractAXElementArray(_ value: CFTypeRef?) -> [LiveAXHandle] {
        guard let value, CFGetTypeID(value) == CFArrayGetTypeID() else {
            return []
        }
        let arrayPtr = Unmanaged.passUnretained(value).toOpaque()
        let cfArray = Unmanaged<CFArray>.fromOpaque(arrayPtr).takeUnretainedValue()
        let count = CFArrayGetCount(cfArray)
        guard count > 0 else {
            return []
        }
        var elements: [LiveAXHandle] = []
        elements.reserveCapacity(count)
        for index in 0..<count {
            guard let itemPtr = CFArrayGetValueAtIndex(cfArray, index) else {
                continue
            }
            let itemObj = Unmanaged<AnyObject>.fromOpaque(itemPtr).takeUnretainedValue()
            if CFGetTypeID(itemObj) == AXUIElementGetTypeID() {
                let elem = Unmanaged<AXUIElement>.fromOpaque(itemPtr).takeUnretainedValue()
                elements.append(LiveAXHandle(element: elem))
            }
        }
        return elements
    }

    private static func nonEmptyString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func formatValuePreview(_ rawValue: CFTypeRef?) -> String? {
        guard let rawValue else { return nil }
        if let stringValue = rawValue as? String {
            return truncatePreview(stringValue)
        }
        if let urlValue = rawValue as? URL {
            return truncatePreview(urlValue.absoluteString)
        }
        if let numberValue = rawValue as? NSNumber {
            return truncatePreview(numberValue.stringValue)
        }
        return nil
    }

    static func truncatePreview(_ text: String, maxCharacters: Int = 120) -> String? {
        guard !text.isEmpty else { return nil }
        if text.count <= maxCharacters {
            return text
        }
        let prefix = text.prefix(max(1, maxCharacters - 1))
        return "\(prefix)…"
    }
}
