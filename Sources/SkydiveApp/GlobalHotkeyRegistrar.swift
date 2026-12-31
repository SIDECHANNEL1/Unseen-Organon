import Carbon.HIToolbox
import Foundation
import SkydiveCore

private let skydiveHotKeySignature: OSType = 0x534B_4456 // 'SKDV'

private final class HotkeyCallbackBox: Sendable {
    let hotKeyID: UInt32
    let onPressed: @MainActor @Sendable () -> Void

    init(hotKeyID: UInt32, onPressed: @escaping @MainActor @Sendable () -> Void) {
        self.hotKeyID = hotKeyID
        self.onPressed = onPressed
    }
}

@MainActor
public protocol GlobalHotkeyBackend: AnyObject {
    func register(
        shortcut: KeyboardShortcutSpec,
        onPressed: @escaping @MainActor @Sendable () -> Void
    ) -> OSStatus
    func unregister()
}

/// Carbon `RegisterEventHotKey` backend for system-wide `Control+Space` HUD summon toggling.
@MainActor
public final class CarbonGlobalHotkeyBackend: GlobalHotkeyBackend {
    private var eventHandlerRef: EventHandlerRef?
    private var eventHotKeyRef: EventHotKeyRef?
    private var retainedBox: Unmanaged<HotkeyCallbackBox>?
    private var nextIdentifierCounter: UInt32 = 1

    public init() {}

    public func register(
        shortcut: KeyboardShortcutSpec,
        onPressed: @escaping @MainActor @Sendable () -> Void
    ) -> OSStatus {
        unregister()

        let assignedID = nextIdentifierCounter
        nextIdentifierCounter &+= 1

        let box = HotkeyCallbackBox(hotKeyID: assignedID, onPressed: onPressed)
        let unmanaged = Unmanaged.passRetained(box)

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let handlerCallback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }

            var pressedID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &pressedID
            )
            guard status == noErr else {
                return status
            }

            let callbackBox = Unmanaged<HotkeyCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard pressedID.signature == skydiveHotKeySignature,
                  pressedID.id == callbackBox.hotKeyID else {
                return OSStatus(eventNotHandledErr)
            }

            let action = callbackBox.onPressed
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    action()
                }
            } else {
                DispatchQueue.main.async {
                    action()
                }
            }
            return noErr
        }

        var installedHandler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            handlerCallback,
            1,
            &eventSpec,
            unmanaged.toOpaque(),
            &installedHandler
        )
        guard installStatus == noErr else {
            unmanaged.release()
            return installStatus
        }

        let hotKeyID = EventHotKeyID(
            signature: skydiveHotKeySignature,
            id: assignedID
        )
        var registeredHotKey: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(shortcut.keyCode),
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &registeredHotKey
        )

        guard registerStatus == noErr else {
            if let installedHandler {
                RemoveEventHandler(installedHandler)
            }
            unmanaged.release()
            return registerStatus
        }

        self.eventHandlerRef = installedHandler
        self.eventHotKeyRef = registeredHotKey
        self.retainedBox = unmanaged
        return noErr
    }

    public func unregister() {
        if let eventHotKeyRef {
            UnregisterEventHotKey(eventHotKeyRef)
            self.eventHotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let retainedBox {
            retainedBox.release()
            self.retainedBox = nil
        }
    }
}

/// Manages the global summon shortcut (`Control+Space` by default) and dispatches HUD summon toggles on `@MainActor`.
@MainActor
public final class GlobalHotkeyRegistrar {
    public private(set) var activeShortcut: KeyboardShortcutSpec?
    public private(set) var lastRegistrationStatus: OSStatus = noErr
    public private(set) var isRegistered: Bool = false

    private let backend: any GlobalHotkeyBackend
    private var summonHandler: (@MainActor @Sendable () -> Void)?

    public init(backend: (any GlobalHotkeyBackend)? = nil) {
        self.backend = backend ?? CarbonGlobalHotkeyBackend()
    }

    @discardableResult
    public func register(
        shortcut: KeyboardShortcutSpec = .defaultControlSpace,
        onSummonToggle: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        self.summonHandler = onSummonToggle
        let status = backend.register(shortcut: shortcut, onPressed: onSummonToggle)
        self.lastRegistrationStatus = status
        if status == noErr {
            self.activeShortcut = shortcut
            self.isRegistered = true
            return true
        } else {
            self.activeShortcut = nil
            self.isRegistered = false
            return false
        }
    }

    @discardableResult
    public func updateShortcut(_ shortcut: KeyboardShortcutSpec) -> Bool {
        guard let summonHandler else {
            activeShortcut = shortcut
            return false
        }
        if isRegistered, activeShortcut == shortcut {
            return true
        }
        return register(shortcut: shortcut, onSummonToggle: summonHandler)
    }

    public func triggerSummonToggleForTesting() {
        summonHandler?()
    }

    public func unregister() {
        backend.unregister()
        isRegistered = false
        activeShortcut = nil
    }
}
