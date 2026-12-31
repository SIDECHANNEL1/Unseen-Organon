import Foundation
import SkydiveCore

/// Dedicated `kVK_Escape` (`0x35`) double-press detector with a `1,000 ms` monotonic window.
///
/// Physical `Esc` events are routed exclusively through this detector and never classify as `manualTakeover`:
/// - First `Esc` key-down while `.acting` arms the `1,000 ms` window without interrupting motor execution.
/// - Second `Esc` key-down within `<= 1,000 ms` triggers an immediate `.stopped` cutoff (`esc_double_press`).
/// - Expiry beyond `1,000 ms` disarms the window cleanly.
public struct EscDoublePressDetector: Sendable, Equatable {
    /// Carbon virtual key code for Escape (`kVK_Escape = 0x35 = 53`).
    public static let escapeKeyCode: UInt16 = 0x35

    /// Canonical `1,000 ms` (`1.0 s`) monotonic double-press window.
    public static let defaultWindowNanoseconds: UInt64 = 1_000_000_000

    public enum Evaluation: Sendable, Equatable {
        case ignoredNotActing
        case consumedNonTriggerEvent
        case armedFirstPress(didExpirePreviousWindow: Bool)
        case triggeredSecondPressStop(elapsedNanoseconds: UInt64)
    }

    public let windowNanoseconds: UInt64
    public private(set) var armedAtContinuousTicks: UInt64?

    public init(windowNanoseconds: UInt64 = EscDoublePressDetector.defaultWindowNanoseconds) {
        self.windowNanoseconds = windowNanoseconds
        self.armedAtContinuousTicks = nil
    }

    public static func isEscapeKeyCode(_ keyCode: UInt16) -> Bool {
        keyCode == escapeKeyCode
    }

    public func isArmed(atContinuousTicks nowTicks: UInt64) -> Bool {
        guard let armedTicks = armedAtContinuousTicks else {
            return false
        }
        return MonotonicTime.elapsedNanoseconds(from: armedTicks, to: nowTicks) <= windowNanoseconds
    }

    @discardableResult
    public mutating func disarmIfExpired(atContinuousTicks nowTicks: UInt64) -> Bool {
        guard let armedTicks = armedAtContinuousTicks else {
            return false
        }
        if MonotonicTime.elapsedNanoseconds(from: armedTicks, to: nowTicks) > windowNanoseconds {
            armedAtContinuousTicks = nil
            return true
        }
        return false
    }

    public mutating func reset() {
        armedAtContinuousTicks = nil
    }

    public mutating func evaluateEscapeEvent(
        isKeyDown: Bool,
        isAutorepeat: Bool = false,
        atContinuousTicks nowTicks: UInt64,
        isActing: Bool = true
    ) -> Evaluation {
        guard isActing else {
            armedAtContinuousTicks = nil
            return .ignoredNotActing
        }

        guard isKeyDown && !isAutorepeat else {
            _ = disarmIfExpired(atContinuousTicks: nowTicks)
            return .consumedNonTriggerEvent
        }

        if let firstPressTicks = armedAtContinuousTicks {
            let elapsedNs = MonotonicTime.elapsedNanoseconds(from: firstPressTicks, to: nowTicks)
            if elapsedNs <= windowNanoseconds {
                armedAtContinuousTicks = nil
                return .triggeredSecondPressStop(elapsedNanoseconds: elapsedNs)
            } else {
                armedAtContinuousTicks = nowTicks
                return .armedFirstPress(didExpirePreviousWindow: true)
            }
        }

        armedAtContinuousTicks = nowTicks
        return .armedFirstPress(didExpirePreviousWindow: false)
    }
}
