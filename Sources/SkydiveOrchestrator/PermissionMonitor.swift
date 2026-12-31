import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import SkydiveCore
import os

public struct SystemPermissionChecker: PermissionChecking, Sendable {
    private let microphoneStatusReader: @Sendable () -> MicrophoneAuthorizationState
    private let microphoneAccessRequester: @Sendable () async -> Bool

    public init() {
        self.microphoneStatusReader = {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                return .authorized
            case .notDetermined:
                return .notDetermined
            case .denied:
                return .denied
            case .restricted:
                return .restricted
            @unknown default:
                return .denied
            }
        }
        self.microphoneAccessRequester = {
            await AVCaptureDevice.requestAccess(for: .audio)
        }
    }

    public init(
        microphoneStatusReader: @escaping @Sendable () -> MicrophoneAuthorizationState,
        microphoneAccessRequester: @escaping @Sendable () async -> Bool
    ) {
        self.microphoneStatusReader = microphoneStatusReader
        self.microphoneAccessRequester = microphoneAccessRequester
    }

    /// Non-prompting macOS TCC preflight status check.
    public func isGranted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .screenRecording:
            return CGPreflightScreenCaptureAccess()
        case .accessibility:
            return AXIsProcessTrusted()
        case .inputMonitoring:
            return CGPreflightListenEventAccess()
        case .microphone:
            return microphoneStatusReader() == .authorized
        }
    }

    /// User-initiated macOS TCC request for the given permission kind.
    public func requestSystemPermission(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .screenRecording:
            return CGRequestScreenCaptureAccess()
        case .accessibility:
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        case .inputMonitoring:
            return CGRequestListenEventAccess()
        case .microphone:
            return microphoneStatusReader() == .authorized
        }
    }

    public func microphoneAuthorizationState() -> MicrophoneAuthorizationState {
        microphoneStatusReader()
    }

    public func requestMicrophoneAccessIfNeeded() async -> Bool {
        switch microphoneStatusReader() {
        case .authorized:
            return true
        case .notDetermined:
            return await microphoneAccessRequester()
        case .denied, .restricted:
            return false
        }
    }

    public func hasAudioInputDevice() -> Bool {
        AVCaptureDevice.default(for: .audio) != nil
    }

    public func openSystemSettings(for target: SettingsNavigationTarget) {
        let urlString: String
        switch target {
        case .permission(.screenRecording):
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .permission(.accessibility):
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .permission(.inputMonitoring):
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        case .permission(.microphone):
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .appleIntelligence:
            urlString = "x-apple.systempreferences:com.apple.Siri-Settings.extension"
        }
        guard let url = URL(string: urlString) else {
            return
        }
        _ = NSWorkspace.shared.open(url)
    }
}

public enum PermissionPreflightResult: Sendable, Equatable {
    case granted
    case denied(PermissionKind)

    public var isGranted: Bool {
        self == .granted
    }

    public var deniedPermission: PermissionKind? {
        if case .denied(let kind) = self {
            return kind
        }
        return nil
    }

    public var pauseReason: PauseReason? {
        if case .denied(let kind) = self {
            return .permissionRevoked(kind)
        }
        return nil
    }

    public var pausedSessionState: SessionState? {
        if let reason = pauseReason {
            return .paused(reason)
        }
        return nil
    }
}

public struct PermissionMonitor: Sendable {
    private let checker: any PermissionChecking

    public init(checker: any PermissionChecking = SystemPermissionChecker()) {
        self.checker = checker
    }

    public func isGranted(_ kind: PermissionKind) -> Bool {
        checker.isGranted(kind)
    }

    public func statuses() -> [PermissionKind: Bool] {
        var snapshot: [PermissionKind: Bool] = [:]
        for kind in PermissionKind.allCases {
            snapshot[kind] = checker.isGranted(kind)
        }
        return snapshot
    }

    public func hasAudioInputDevice() -> Bool {
        checker.hasAudioInputDevice()
    }

    /// Passive 4-state microphone TCC query (`0` OS TCC prompts).
    public func microphoneAuthorizationState() -> MicrophoneAuthorizationState {
        checker.microphoneAuthorizationState()
    }

    /// User-initiated microphone TCC request: prompts once iff `.notDetermined`;
    /// returns `true` on `.authorized` and `false` on `.denied` / `.restricted` with `0` OS prompts.
    @discardableResult
    public func requestMicrophonePermissionIfNotDetermined() async -> Bool {
        switch checker.microphoneAuthorizationState() {
        case .authorized:
            return true
        case .notDetermined:
            return await checker.requestMicrophoneAccessIfNeeded()
        case .denied, .restricted:
            return false
        }
    }

    /// Pre-capture TCC check executed before `PerceptionCapturing.captureSnapshot`.
    /// Never triggers OS TCC prompts.
    public func preflightCapture(requiresScreenRecording: Bool = false) -> PermissionPreflightResult {
        if requiresScreenRecording && !checker.isGranted(.screenRecording) {
            return .denied(.screenRecording)
        }
        if !checker.isGranted(.accessibility) {
            return .denied(.accessibility)
        }
        return .granted
    }

    /// Pre-action TCC check executed immediately before `MotorExecuting` dispatch.
    /// Never triggers OS TCC prompts.
    public func preflightAction() -> PermissionPreflightResult {
        if !checker.isGranted(.accessibility) {
            return .denied(.accessibility)
        }
        return .granted
    }

    /// Pre-listening TCC check executed before entering Voice Mode `.listening`.
    /// Never triggers OS TCC prompts.
    public func preflightVoiceListening() -> PermissionPreflightResult {
        if !checker.isGranted(.microphone) || checker.microphoneAuthorizationState() != .authorized {
            return .denied(.microphone)
        }
        return .granted
    }

    /// Explicit user-initiated System Settings navigation (never invoked automatically by preflight).
    /// When targeting a missing TCC permission, requests the OS permission first so macOS registers
    /// this build's code signature before opening the Privacy & Security pane.
    public func openSettings(for target: SettingsNavigationTarget) {
        if case .permission(let kind) = target, !checker.isGranted(kind) {
            _ = checker.requestSystemPermission(kind)
        }
        checker.openSystemSettings(for: target)
    }
}

// MARK: - Opt-In Screen-Recording & Accessibility Fault-Injection Seam (Forwards Microphone TCC Unaltered)

public final class SimulatableSystemPermissionChecker: PermissionChecking, Sendable {
    private let underlying: any PermissionChecking
    private let simulatedScreenRecordingRevokedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let simulatedAccessibilityGrantedOverrideLock = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    public init(underlying: any PermissionChecking = SystemPermissionChecker()) {
        self.underlying = underlying
    }

    public func setSimulatedScreenRecordingRevoked(_ isRevoked: Bool) {
        simulatedScreenRecordingRevokedLock.withLock { $0 = isRevoked }
    }

    public var isSimulatedScreenRecordingRevoked: Bool {
        simulatedScreenRecordingRevokedLock.withLock { $0 }
    }

    public func setSimulatedAccessibilityGrantedOverride(_ overrideValue: Bool?) {
        simulatedAccessibilityGrantedOverrideLock.withLock { $0 = overrideValue }
    }

    public func isGranted(_ kind: PermissionKind) -> Bool {
        if kind == .screenRecording, simulatedScreenRecordingRevokedLock.withLock({ $0 }) {
            return false
        }
        if kind == .accessibility,
           let accessibilityOverride = simulatedAccessibilityGrantedOverrideLock.withLock({ $0 }) {
            return accessibilityOverride
        }
        return underlying.isGranted(kind)
    }

    public func requestSystemPermission(_ kind: PermissionKind) -> Bool {
        underlying.requestSystemPermission(kind)
    }

    public func microphoneAuthorizationState() -> MicrophoneAuthorizationState {
        underlying.microphoneAuthorizationState()
    }

    public func requestMicrophoneAccessIfNeeded() async -> Bool {
        await underlying.requestMicrophoneAccessIfNeeded()
    }

    public func hasAudioInputDevice() -> Bool {
        underlying.hasAudioInputDevice()
    }

    public func openSystemSettings(for target: SettingsNavigationTarget) {
        underlying.openSystemSettings(for: target)
    }
}
