import Foundation
import SkydiveCore
import SkydiveOrchestrator
import XCTest
import os

private struct PermissionCheckerState: Sendable {
    var grants: [PermissionKind: Bool]
    var audioInputAvailable: Bool
    var requestedPermissions: [PermissionKind]
    var openedTargets: [SettingsNavigationTarget]
    var eventLog: [String]
}

private final class FakePermissionChecker: PermissionChecking, Sendable {
    private let lock: OSAllocatedUnfairLock<PermissionCheckerState>

    init(
        grants: [PermissionKind: Bool] = [
            .screenRecording: true,
            .accessibility: true,
            .inputMonitoring: true,
            .microphone: true
        ],
        audioInputAvailable: Bool = true
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: PermissionCheckerState(
                grants: grants,
                audioInputAvailable: audioInputAvailable,
                requestedPermissions: [],
                openedTargets: [],
                eventLog: []
            )
        )
    }

    static func kindLabel(_ kind: PermissionKind) -> String {
        switch kind {
        case .screenRecording:
            return "screenRecording"
        case .accessibility:
            return "accessibility"
        case .inputMonitoring:
            return "inputMonitoring"
        case .microphone:
            return "microphone"
        }
    }

    static func targetLabel(_ target: SettingsNavigationTarget) -> String {
        switch target {
        case .permission(let kind):
            return "permission(\(kindLabel(kind)))"
        case .appleIntelligence:
            return "appleIntelligence"
        }
    }

    func setGranted(_ granted: Bool, for kind: PermissionKind) {
        lock.withLock { state in
            state.grants[kind] = granted
        }
    }

    func setAudioInputAvailable(_ available: Bool) {
        lock.withLock { state in
            state.audioInputAvailable = available
        }
    }

    func requestedSystemPermissions() -> [PermissionKind] {
        lock.withLock { $0.requestedPermissions }
    }

    func openedSettingsTargets() -> [SettingsNavigationTarget] {
        lock.withLock { $0.openedTargets }
    }

    func recordedEvents() -> [String] {
        lock.withLock { $0.eventLog }
    }

    func isGranted(_ kind: PermissionKind) -> Bool {
        lock.withLock { state in
            state.grants[kind] ?? false
        }
    }

    func requestSystemPermission(_ kind: PermissionKind) -> Bool {
        lock.withLock { state in
            state.requestedPermissions.append(kind)
            state.eventLog.append("request:\(Self.kindLabel(kind))")
            return state.grants[kind] ?? false
        }
    }

    func hasAudioInputDevice() -> Bool {
        lock.withLock { $0.audioInputAvailable }
    }

    func openSystemSettings(for target: SettingsNavigationTarget) {
        lock.withLock { state in
            state.openedTargets.append(target)
            state.eventLog.append("open:\(Self.targetLabel(target))")
        }
    }
}

final class PermissionMonitorTests: XCTestCase {
    func testPreflightCaptureInM1aAXModeChecksAccessibilityWithoutPrompting() {
        let checker = FakePermissionChecker(
            grants: [
                .screenRecording: false,
                .accessibility: true,
                .inputMonitoring: false,
                .microphone: false
            ]
        )
        let monitor = PermissionMonitor(checker: checker)

        let result = monitor.preflightCapture()
        XCTAssertEqual(result, .granted)
        XCTAssertTrue(result.isGranted)
        XCTAssertNil(result.deniedPermission)
        XCTAssertNil(result.pauseReason)
        XCTAssertNil(result.pausedSessionState)
        XCTAssertTrue(checker.openedSettingsTargets().isEmpty)
    }

    func testPreflightCaptureBlocksMissingAccessibilityAndMapsToPermissionRevokedPause() {
        let checker = FakePermissionChecker(
            grants: [
                .screenRecording: true,
                .accessibility: false,
                .inputMonitoring: true,
                .microphone: true
            ]
        )
        let monitor = PermissionMonitor(checker: checker)

        let result = monitor.preflightCapture()
        XCTAssertEqual(result, .denied(.accessibility))
        XCTAssertFalse(result.isGranted)
        XCTAssertEqual(result.deniedPermission, .accessibility)
        XCTAssertEqual(result.pauseReason, .permissionRevoked(.accessibility))
        XCTAssertEqual(result.pausedSessionState, .paused(.permissionRevoked(.accessibility)))
        XCTAssertTrue(checker.openedSettingsTargets().isEmpty)
    }

    func testPreflightCaptureWithScreenRecordingRequirementChecksScreenRecordingThenAccessibility() {
        let checker = FakePermissionChecker(
            grants: [
                .screenRecording: false,
                .accessibility: false,
                .inputMonitoring: false,
                .microphone: false
            ]
        )
        let monitor = PermissionMonitor(checker: checker)

        XCTAssertEqual(
            monitor.preflightCapture(requiresScreenRecording: true),
            .denied(.screenRecording)
        )

        checker.setGranted(true, for: .screenRecording)
        XCTAssertEqual(
            monitor.preflightCapture(requiresScreenRecording: true),
            .denied(.accessibility)
        )

        checker.setGranted(true, for: .accessibility)
        XCTAssertEqual(
            monitor.preflightCapture(requiresScreenRecording: true),
            .granted
        )
        XCTAssertTrue(checker.openedSettingsTargets().isEmpty)
    }

    func testPreflightActionDetectsMidTaskAccessibilityRevocationWithoutTCCPrompt() {
        let checker = FakePermissionChecker()
        let monitor = PermissionMonitor(checker: checker)

        XCTAssertEqual(monitor.preflightCapture(), .granted)
        XCTAssertEqual(monitor.preflightAction(), .granted)

        // Simulate mid-turn TCC revocation before motor dispatch.
        checker.setGranted(false, for: .accessibility)

        let actionResult = monitor.preflightAction()
        XCTAssertEqual(actionResult, .denied(.accessibility))
        XCTAssertEqual(actionResult.pausedSessionState, .paused(.permissionRevoked(.accessibility)))
        XCTAssertTrue(checker.openedSettingsTargets().isEmpty)
    }

    func testVoiceListeningPreflightStatusesAndExplicitSettingsNavigation() {
        let checker = FakePermissionChecker(
            grants: [
                .screenRecording: true,
                .accessibility: true,
                .inputMonitoring: false,
                .microphone: false
            ],
            audioInputAvailable: false
        )
        let monitor = PermissionMonitor(checker: checker)

        XCTAssertEqual(monitor.preflightVoiceListening(), .denied(.microphone))
        XCTAssertFalse(monitor.hasAudioInputDevice())

        let statuses = monitor.statuses()
        XCTAssertEqual(statuses.count, PermissionKind.allCases.count)
        XCTAssertEqual(statuses[.screenRecording], true)
        XCTAssertEqual(statuses[.accessibility], true)
        XCTAssertEqual(statuses[.inputMonitoring], false)
        XCTAssertEqual(statuses[.microphone], false)
        XCTAssertTrue(checker.openedSettingsTargets().isEmpty)

        checker.setGranted(true, for: .microphone)
        checker.setAudioInputAvailable(true)
        XCTAssertEqual(monitor.preflightVoiceListening(), .granted)
        XCTAssertTrue(monitor.hasAudioInputDevice())

        monitor.openSettings(for: .permission(.microphone))
        monitor.openSettings(for: .appleIntelligence)
        XCTAssertTrue(checker.requestedSystemPermissions().isEmpty)
        XCTAssertEqual(
            checker.openedSettingsTargets(),
            [.permission(.microphone), .appleIntelligence]
        )
    }

    func testOpenSettingsRequestsMissingSystemPermissionBeforeOpeningPrivacyPane() {
        for missingKind in [
            PermissionKind.screenRecording,
            .accessibility,
            .inputMonitoring
        ] {
            let checker = FakePermissionChecker(
                grants: [
                    .screenRecording: missingKind != .screenRecording,
                    .accessibility: missingKind != .accessibility,
                    .inputMonitoring: missingKind != .inputMonitoring,
                    .microphone: true
                ]
            )
            let monitor = PermissionMonitor(checker: checker)
            let label = FakePermissionChecker.kindLabel(missingKind)

            monitor.openSettings(for: .permission(missingKind))

            XCTAssertEqual(checker.requestedSystemPermissions(), [missingKind])
            XCTAssertEqual(checker.openedSettingsTargets(), [.permission(missingKind)])
            XCTAssertEqual(
                checker.recordedEvents(),
                ["request:\(label)", "open:permission(\(label))"]
            )
        }
    }

    func testOpenSettingsSkipsPermissionRequestWhenAlreadyGrantedOrOpeningAppleIntelligence() {
        // 1. Already granted permissions only open the settings pane with zero request calls.
        let grantedChecker = FakePermissionChecker(
            grants: [
                .screenRecording: true,
                .accessibility: true,
                .inputMonitoring: true,
                .microphone: true
            ]
        )
        let grantedMonitor = PermissionMonitor(checker: grantedChecker)

        for kind in [
            PermissionKind.screenRecording,
            .accessibility,
            .inputMonitoring,
            .microphone
        ] {
            grantedMonitor.openSettings(for: .permission(kind))
        }

        XCTAssertTrue(grantedChecker.requestedSystemPermissions().isEmpty)
        XCTAssertEqual(
            grantedChecker.openedSettingsTargets(),
            [
                .permission(.screenRecording),
                .permission(.accessibility),
                .permission(.inputMonitoring),
                .permission(.microphone)
            ]
        )
        XCTAssertEqual(
            grantedChecker.recordedEvents(),
            [
                "open:permission(screenRecording)",
                "open:permission(accessibility)",
                "open:permission(inputMonitoring)",
                "open:permission(microphone)"
            ]
        )

        // 2. .appleIntelligence target only opens the pane with zero request calls even when permissions are missing.
        let ungrantedChecker = FakePermissionChecker(
            grants: [
                .screenRecording: false,
                .accessibility: false,
                .inputMonitoring: false,
                .microphone: false
            ]
        )
        let ungrantedMonitor = PermissionMonitor(checker: ungrantedChecker)

        ungrantedMonitor.openSettings(for: .appleIntelligence)

        XCTAssertTrue(ungrantedChecker.requestedSystemPermissions().isEmpty)
        XCTAssertEqual(ungrantedChecker.openedSettingsTargets(), [.appleIntelligence])
        XCTAssertEqual(ungrantedChecker.recordedEvents(), ["open:appleIntelligence"])
    }

    func testPassivePreflightsAndStatusesNeverCallRequestSystemPermission() {
        let checker = FakePermissionChecker(
            grants: [
                .screenRecording: false,
                .accessibility: false,
                .inputMonitoring: false,
                .microphone: false
            ],
            audioInputAvailable: false
        )
        let monitor = PermissionMonitor(checker: checker)

        for kind in PermissionKind.allCases {
            XCTAssertFalse(monitor.isGranted(kind))
        }
        XCTAssertEqual(monitor.statuses().values.filter { $0 }.count, 0)
        XCTAssertEqual(monitor.preflightCapture(requiresScreenRecording: false), .denied(.accessibility))
        XCTAssertEqual(monitor.preflightCapture(requiresScreenRecording: true), .denied(.screenRecording))
        XCTAssertEqual(monitor.preflightAction(), .denied(.accessibility))
        XCTAssertEqual(monitor.preflightVoiceListening(), .denied(.microphone))
        XCTAssertEqual(monitor.microphoneAuthorizationState(), .denied)
        XCTAssertFalse(monitor.hasAudioInputDevice())

        XCTAssertTrue(checker.requestedSystemPermissions().isEmpty)
        XCTAssertTrue(checker.openedSettingsTargets().isEmpty)
        XCTAssertTrue(checker.recordedEvents().isEmpty)
    }

    func testSystemPermissionCheckerAndMonitorPromptOnceOnNotDeterminedAndNeverPromptOnAuthorizedDeniedOrRestricted() async {
        // Advisory #2 invariant: 100% offline fake & closure-injected verification (NEVER calls real AVCaptureDevice.requestAccess).
        struct MicrophonePromptHarnessState: Sendable {
            var authState: MicrophoneAuthorizationState
            var requestOutcome: Bool
            var promptCount: Int = 0
        }

        final class MicrophoneStateFakePermissionChecker: PermissionChecking, Sendable {
            private let lock: OSAllocatedUnfairLock<MicrophonePromptHarnessState>

            init(
                initialState: MicrophoneAuthorizationState,
                requestOutcome: Bool
            ) {
                self.lock = OSAllocatedUnfairLock(
                    initialState: MicrophonePromptHarnessState(
                        authState: initialState,
                        requestOutcome: requestOutcome
                    )
                )
            }

            func configure(state: MicrophoneAuthorizationState, requestOutcome: Bool) {
                lock.withLock {
                    $0.authState = state
                    $0.requestOutcome = requestOutcome
                }
            }

            func promptCount() -> Int {
                lock.withLock { $0.promptCount }
            }

            func isGranted(_ kind: PermissionKind) -> Bool {
                if kind == .microphone {
                    return microphoneAuthorizationState() == .authorized
                }
                return true
            }

            func hasAudioInputDevice() -> Bool {
                true
            }

            func openSystemSettings(for target: SettingsNavigationTarget) {}

            func microphoneAuthorizationState() -> MicrophoneAuthorizationState {
                lock.withLock { $0.authState }
            }

            func requestMicrophoneAccessIfNeeded() async -> Bool {
                lock.withLock { state in
                    guard state.authState == .notDetermined else {
                        return state.authState == .authorized
                    }
                    state.promptCount += 1
                    state.authState = state.requestOutcome ? .authorized : .denied
                    return state.requestOutcome
                }
            }
        }

        // Part A: Fake `PermissionChecking` driven through `PermissionMonitor`.
        let fakeChecker = MicrophoneStateFakePermissionChecker(
            initialState: .notDetermined,
            requestOutcome: true
        )
        let fakeMonitor = PermissionMonitor(checker: fakeChecker)

        // Passive preflight & statuses must NEVER prompt.
        XCTAssertEqual(fakeMonitor.microphoneAuthorizationState(), .notDetermined)
        XCTAssertEqual(fakeMonitor.preflightVoiceListening(), .denied(.microphone))
        XCTAssertEqual(fakeMonitor.statuses()[.microphone], false)
        XCTAssertEqual(fakeChecker.promptCount(), 0)

        // 1. `.notDetermined` -> grant prompts once and resolves to `.authorized` (`true`).
        let grantedFromNotDetermined = await fakeMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertTrue(grantedFromNotDetermined)
        XCTAssertEqual(fakeChecker.promptCount(), 1)
        XCTAssertEqual(fakeMonitor.microphoneAuthorizationState(), .authorized)
        XCTAssertEqual(fakeMonitor.preflightVoiceListening(), .granted)

        // 2. Subsequent call on `.authorized` returns `true` with 0 additional prompts.
        let grantedWhenAlreadyAuthorized = await fakeMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertTrue(grantedWhenAlreadyAuthorized)
        XCTAssertEqual(fakeChecker.promptCount(), 1)

        // 3. `.notDetermined` -> deny prompts once and resolves to `.denied` (`false`).
        fakeChecker.configure(state: .notDetermined, requestOutcome: false)
        let deniedFromNotDetermined = await fakeMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(deniedFromNotDetermined)
        XCTAssertEqual(fakeChecker.promptCount(), 2)
        XCTAssertEqual(fakeMonitor.microphoneAuthorizationState(), .denied)

        // 4. `.denied` and `.restricted` return `false` immediately with 0 prompts.
        let deniedNoPrompt = await fakeMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(deniedNoPrompt)
        XCTAssertEqual(fakeChecker.promptCount(), 2)

        fakeChecker.configure(state: .restricted, requestOutcome: true)
        XCTAssertEqual(fakeMonitor.microphoneAuthorizationState(), .restricted)
        XCTAssertEqual(fakeMonitor.preflightVoiceListening(), .denied(.microphone))
        let restrictedNoPrompt = await fakeMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(restrictedNoPrompt)
        XCTAssertEqual(fakeChecker.promptCount(), 2)

        // Part B: Direct `SystemPermissionChecker(microphoneStatusReader:microphoneAccessRequester:)` verification (0 TCC calls).
        let systemBox = OSAllocatedUnfairLock(
            initialState: MicrophonePromptHarnessState(
                authState: .notDetermined,
                requestOutcome: true
            )
        )
        let injectedSystemChecker = SystemPermissionChecker(
            microphoneStatusReader: {
                systemBox.withLock { $0.authState }
            },
            microphoneAccessRequester: {
                systemBox.withLock { state in
                    state.promptCount += 1
                    state.authState = state.requestOutcome ? .authorized : .denied
                    return state.requestOutcome
                }
            }
        )
        let systemMonitor = PermissionMonitor(checker: injectedSystemChecker)

        XCTAssertEqual(systemMonitor.microphoneAuthorizationState(), .notDetermined)
        XCTAssertFalse(injectedSystemChecker.isGranted(.microphone))
        XCTAssertEqual(systemBox.withLock { $0.promptCount }, 0)

        let sysGranted = await systemMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertTrue(sysGranted)
        XCTAssertTrue(injectedSystemChecker.isGranted(.microphone))
        XCTAssertEqual(systemBox.withLock { $0.promptCount }, 1)

        // Calling again on `.authorized`, `.denied`, and `.restricted` never invokes `microphoneAccessRequester`.
        let sysAuthorizedAgain = await systemMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertTrue(sysAuthorizedAgain)
        XCTAssertEqual(systemBox.withLock { $0.promptCount }, 1)

        systemBox.withLock {
            $0.authState = .denied
            $0.requestOutcome = true
        }
        let sysDenied = await systemMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(sysDenied)
        XCTAssertFalse(injectedSystemChecker.isGranted(.microphone))
        XCTAssertEqual(systemBox.withLock { $0.promptCount }, 1)

        systemBox.withLock {
            $0.authState = .restricted
            $0.requestOutcome = true
        }
        let sysRestricted = await systemMonitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(sysRestricted)
        XCTAssertFalse(injectedSystemChecker.isGranted(.microphone))
        XCTAssertFalse(injectedSystemChecker.requestSystemPermission(.microphone))
        XCTAssertEqual(systemBox.withLock { $0.promptCount }, 1)

        systemBox.withLock {
            $0.authState = .authorized
        }
        XCTAssertTrue(injectedSystemChecker.requestSystemPermission(.microphone))
        XCTAssertEqual(systemBox.withLock { $0.promptCount }, 1)
    }

    func testSimulatableSystemPermissionCheckerForwardsAllMicrophoneStatesAndRequestAccessThroughPermissionMonitorWhilePreservingScreenAndAXSimulation() async {
        // Advisory #3 invariant: 100% fake-injected offline verification (0 host TCC prompts).
        struct SimulatableHarnessState: Sendable {
            var screenRecordingGranted: Bool = true
            var accessibilityGranted: Bool = true
            var inputMonitoringGranted: Bool = true
            var microphoneState: MicrophoneAuthorizationState = .notDetermined
            var microphoneRequestOutcome: Bool = true
            var requestAccessCallCount: Int = 0
            var requestedSystemPermissions: [PermissionKind] = []
            var eventLog: [String] = []
            var audioInputAvailable: Bool = true
            var openedTargets: [SettingsNavigationTarget] = []
        }

        final class UnderlyingFakePermissionChecker: PermissionChecking, Sendable {
            private let lock = OSAllocatedUnfairLock(initialState: SimulatableHarnessState())

            func configureMicrophone(state: MicrophoneAuthorizationState, requestOutcome: Bool) {
                lock.withLock {
                    $0.microphoneState = state
                    $0.microphoneRequestOutcome = requestOutcome
                }
            }

            func setUnderlyingPermissions(screenRecording: Bool, accessibility: Bool, inputMonitoring: Bool = true) {
                lock.withLock {
                    $0.screenRecordingGranted = screenRecording
                    $0.accessibilityGranted = accessibility
                    $0.inputMonitoringGranted = inputMonitoring
                }
            }

            func setAudioInputAvailable(_ available: Bool) {
                lock.withLock { $0.audioInputAvailable = available }
            }

            func requestAccessCallCount() -> Int {
                lock.withLock { $0.requestAccessCallCount }
            }

            func requestedSystemPermissions() -> [PermissionKind] {
                lock.withLock { $0.requestedSystemPermissions }
            }

            func recordedEvents() -> [String] {
                lock.withLock { $0.eventLog }
            }

            func openedSettingsTargets() -> [SettingsNavigationTarget] {
                lock.withLock { $0.openedTargets }
            }

            func isGranted(_ kind: PermissionKind) -> Bool {
                lock.withLock { state in
                    switch kind {
                    case .screenRecording:
                        return state.screenRecordingGranted
                    case .accessibility:
                        return state.accessibilityGranted
                    case .inputMonitoring:
                        return state.inputMonitoringGranted
                    case .microphone:
                        return state.microphoneState == .authorized
                    }
                }
            }

            func requestSystemPermission(_ kind: PermissionKind) -> Bool {
                lock.withLock { state in
                    state.requestedSystemPermissions.append(kind)
                    state.eventLog.append("request:\(FakePermissionChecker.kindLabel(kind))")
                    switch kind {
                    case .screenRecording:
                        return state.screenRecordingGranted
                    case .accessibility:
                        return state.accessibilityGranted
                    case .inputMonitoring:
                        return state.inputMonitoringGranted
                    case .microphone:
                        return state.microphoneState == .authorized
                    }
                }
            }

            func microphoneAuthorizationState() -> MicrophoneAuthorizationState {
                lock.withLock { $0.microphoneState }
            }

            func requestMicrophoneAccessIfNeeded() async -> Bool {
                lock.withLock { state in
                    state.requestAccessCallCount += 1
                    guard state.microphoneState == .notDetermined else {
                        return state.microphoneState == .authorized
                    }
                    state.microphoneState = state.microphoneRequestOutcome ? .authorized : .denied
                    return state.microphoneRequestOutcome
                }
            }

            func hasAudioInputDevice() -> Bool {
                lock.withLock { $0.audioInputAvailable }
            }

            func openSystemSettings(for target: SettingsNavigationTarget) {
                lock.withLock {
                    $0.openedTargets.append(target)
                    $0.eventLog.append("open:\(FakePermissionChecker.targetLabel(target))")
                }
            }
        }

        let fakeChecker = UnderlyingFakePermissionChecker()
        let simulatableWrapper = SimulatableSystemPermissionChecker(underlying: fakeChecker)
        let monitor = PermissionMonitor(checker: simulatableWrapper)

        // 1. Passive forwarding across all four MicrophoneAuthorizationState cases (0 requestAccess calls).
        for expectedState in [
            MicrophoneAuthorizationState.notDetermined,
            .authorized,
            .denied,
            .restricted
        ] {
            fakeChecker.configureMicrophone(state: expectedState, requestOutcome: true)
            XCTAssertEqual(simulatableWrapper.microphoneAuthorizationState(), expectedState)
            XCTAssertEqual(monitor.microphoneAuthorizationState(), expectedState)
            XCTAssertEqual(simulatableWrapper.isGranted(.microphone), expectedState == .authorized)
            XCTAssertEqual(monitor.statuses()[.microphone], expectedState == .authorized)
            XCTAssertEqual(
                monitor.preflightVoiceListening(),
                expectedState == .authorized ? .granted : .denied(.microphone)
            )
        }
        XCTAssertEqual(fakeChecker.requestAccessCallCount(), 0)

        // 2. Request forwarding: single requestMicrophoneAccessIfNeeded() call on .notDetermined (grant -> .authorized).
        fakeChecker.configureMicrophone(state: .notDetermined, requestOutcome: true)
        let granted = await monitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertTrue(granted)
        XCTAssertEqual(fakeChecker.requestAccessCallCount(), 1)
        XCTAssertEqual(monitor.microphoneAuthorizationState(), .authorized)
        XCTAssertEqual(monitor.preflightVoiceListening(), .granted)

        // 0 calls when already .authorized.
        let alreadyAuthorized = await monitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertTrue(alreadyAuthorized)
        XCTAssertEqual(fakeChecker.requestAccessCallCount(), 1)

        // Single requestMicrophoneAccessIfNeeded() call on .notDetermined (deny -> .denied).
        fakeChecker.configureMicrophone(state: .notDetermined, requestOutcome: false)
        let deniedOnPrompt = await monitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(deniedOnPrompt)
        XCTAssertEqual(fakeChecker.requestAccessCallCount(), 2)
        XCTAssertEqual(monitor.microphoneAuthorizationState(), .denied)
        XCTAssertEqual(monitor.preflightVoiceListening(), .denied(.microphone))

        // 0 calls on .denied and .restricted.
        let deniedAgain = await monitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(deniedAgain)
        XCTAssertEqual(fakeChecker.requestAccessCallCount(), 2)

        fakeChecker.configureMicrophone(state: .restricted, requestOutcome: true)
        let restrictedResult = await monitor.requestMicrophonePermissionIfNotDetermined()
        XCTAssertFalse(restrictedResult)
        XCTAssertEqual(fakeChecker.requestAccessCallCount(), 2)

        // Direct wrapper async forwarding check.
        fakeChecker.configureMicrophone(state: .notDetermined, requestOutcome: true)
        let directWrapperGrant = await simulatableWrapper.requestMicrophoneAccessIfNeeded()
        XCTAssertTrue(directWrapperGrant)
        XCTAssertEqual(fakeChecker.requestAccessCallCount(), 3)
        XCTAssertEqual(simulatableWrapper.microphoneAuthorizationState(), .authorized)

        // 3. M2 .screenRecording and .accessibility simulation overrides remain 100% preserved & independent of mic state.
        fakeChecker.setUnderlyingPermissions(screenRecording: true, accessibility: false)
        XCTAssertFalse(simulatableWrapper.isSimulatedScreenRecordingRevoked)
        XCTAssertEqual(monitor.preflightCapture(requiresScreenRecording: true), .denied(.accessibility))

        simulatableWrapper.setSimulatedAccessibilityGrantedOverride(true)
        XCTAssertEqual(monitor.preflightCapture(requiresScreenRecording: true), .granted)
        XCTAssertEqual(monitor.preflightAction(), .granted)

        simulatableWrapper.setSimulatedScreenRecordingRevoked(true)
        XCTAssertTrue(simulatableWrapper.isSimulatedScreenRecordingRevoked)
        XCTAssertFalse(simulatableWrapper.isGranted(.screenRecording))
        XCTAssertEqual(monitor.preflightCapture(requiresScreenRecording: true), .denied(.screenRecording))
        // Microphone forwarding remains unaffected while screen/AX simulations are active.
        XCTAssertEqual(monitor.microphoneAuthorizationState(), .authorized)
        XCTAssertEqual(monitor.preflightVoiceListening(), .granted)

        simulatableWrapper.setSimulatedScreenRecordingRevoked(false)
        simulatableWrapper.setSimulatedAccessibilityGrantedOverride(false)
        XCTAssertEqual(monitor.preflightAction(), .denied(.accessibility))

        simulatableWrapper.setSimulatedAccessibilityGrantedOverride(nil)
        fakeChecker.setUnderlyingPermissions(screenRecording: true, accessibility: true)
        XCTAssertEqual(monitor.preflightCapture(requiresScreenRecording: true), .granted)

        // Audio device & System Settings forwarding remain unaltered.
        fakeChecker.setAudioInputAvailable(false)
        XCTAssertFalse(monitor.hasAudioInputDevice())
        fakeChecker.setAudioInputAvailable(true)
        XCTAssertTrue(monitor.hasAudioInputDevice())

        monitor.openSettings(for: .permission(.microphone))
        XCTAssertTrue(fakeChecker.requestedSystemPermissions().isEmpty)
        XCTAssertEqual(fakeChecker.openedSettingsTargets(), [.permission(.microphone)])

        // 4. requestSystemPermission forwards directly and via PermissionMonitor.openSettings when missing.
        fakeChecker.setUnderlyingPermissions(screenRecording: false, accessibility: true, inputMonitoring: false)
        XCTAssertFalse(simulatableWrapper.requestSystemPermission(.screenRecording))
        XCTAssertTrue(simulatableWrapper.requestSystemPermission(.accessibility))
        monitor.openSettings(for: .permission(.inputMonitoring))
        XCTAssertEqual(
            fakeChecker.requestedSystemPermissions(),
            [.screenRecording, .accessibility, .inputMonitoring]
        )
        XCTAssertEqual(
            fakeChecker.recordedEvents(),
            [
                "open:permission(microphone)",
                "request:screenRecording",
                "request:accessibility",
                "request:inputMonitoring",
                "open:permission(inputMonitoring)"
            ]
        )
    }
}
