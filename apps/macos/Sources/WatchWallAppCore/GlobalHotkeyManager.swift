import Carbon.HIToolbox
import Foundation
import os

@MainActor
public protocol GlobalHotkeyRegistering: AnyObject {
    func register(shortcut: GlobalHotkeyShortcut, handler: @escaping @MainActor () -> Void) throws
    func unregister()
}

@MainActor
public final class CarbonGlobalHotkeyRegistrar: GlobalHotkeyRegistering {
    private static let signature: UInt32 = 0x5757484B // WWHK
    private static var nextID: UInt32 = 0

    @MainActor
    private final class Callback {
        let id: UInt32
        var trigger: (@MainActor () -> Void)?

        init(id: UInt32, trigger: @escaping @MainActor () -> Void) {
            self.id = id
            self.trigger = trigger
        }

        func handle(signature: UInt32, id: UInt32) -> OSStatus {
            guard signature == CarbonGlobalHotkeyRegistrar.signature, id == self.id, let trigger else {
                return OSStatus(eventNotHandledErr)
            }
            trigger()
            return noErr
        }
    }

    private struct Registration {
        let hotkey: EventHotKeyRef
        let eventHandler: EventHandlerRef
        // Carbon holds the user-data pointer for as long as the event handler is installed.
        let callback: Callback
    }

    private let registration = OSAllocatedUnfairLock<Registration?>(uncheckedState: nil)

    public init() {}

    public func register(shortcut: GlobalHotkeyShortcut, handler: @escaping @MainActor () -> Void) throws {
        unregister()
        Self.nextID &+= 1
        let callback = Callback(id: Self.nextID, trigger: handler)
        let eventTarget = GetApplicationEventTarget()
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var eventHandler: EventHandlerRef?
        let status = InstallEventHandler(
            eventTarget, Self.handleKeyPress, 1, &eventSpec, Unmanaged.passUnretained(callback).toOpaque(), &eventHandler
        )
        guard status == noErr, let eventHandler else { throw RegistrationError.eventHandler(status) }

        let eventID = EventHotKeyID(signature: Self.signature, id: callback.id)
        var hotkey: EventHotKeyRef?
        let result = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, eventID, eventTarget, 0, &hotkey)
        guard result == noErr, let hotkey else {
            RemoveEventHandler(eventHandler)
            throw RegistrationError.hotkey(shortcut.displayString, result)
        }
        registration.withLockUnchecked { $0 = Registration(hotkey: hotkey, eventHandler: eventHandler, callback: callback) }
    }

    public func unregister() {
        Self.removeRegistration(registration)
    }

    deinit {
        let registration = registration
        if Thread.isMainThread {
            MainActor.assumeIsolated { Self.removeRegistration(registration) }
        } else {
            Task { @MainActor in Self.removeRegistration(registration) }
        }
    }

    private static func removeRegistration(_ storage: OSAllocatedUnfairLock<Registration?>) {
        let registration = storage.withLockUnchecked { registration in
            defer { registration = nil }
            return registration
        }
        guard let registration else { return }
        registration.callback.trigger = nil
        UnregisterEventHotKey(registration.hotkey)
        RemoveEventHandler(registration.eventHandler)
    }

    private nonisolated static let handleKeyPress: EventHandlerUPP = { _, event, userData in
        guard Thread.isMainThread, let event, let userData else { return OSStatus(eventNotHandledErr) }
        var id = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &id
        )
        guard status == noErr else { return status }
        let callback = Unmanaged<Callback>.fromOpaque(userData).takeUnretainedValue()
        return MainActor.assumeIsolated { callback.handle(signature: id.signature, id: id.id) }
    }

    private enum RegistrationError: LocalizedError {
        case eventHandler(OSStatus)
        case hotkey(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case let .eventHandler(status): "Could not install the global shortcut handler (macOS error \(status))."
            case let .hotkey(shortcut, status): "Could not register \(shortcut) as a global shortcut (macOS error \(status))."
            }
        }
    }
}

@MainActor
public final class GlobalHotkeyManager {
    public private(set) var isRegistered = false
    public private(set) var lastError: String?
    public private(set) var activeShortcut: GlobalHotkeyShortcut?

    private let registrar: any GlobalHotkeyRegistering
    private var onTrigger: (@MainActor () -> Void)?

    public init(registrar: any GlobalHotkeyRegistering = CarbonGlobalHotkeyRegistrar()) {
        self.registrar = registrar
    }

    public func apply(enabled: Bool, shortcut: GlobalHotkeyShortcut, onTrigger: @escaping @MainActor () -> Void) {
        guard enabled else {
            stop()
            return
        }
        if isRegistered, activeShortcut == shortcut {
            self.onTrigger = onTrigger
            return
        }
        stop()
        do {
            try registrar.register(shortcut: shortcut) { [weak self] in self?.onTrigger?() }
            self.onTrigger = onTrigger
            isRegistered = true
            activeShortcut = shortcut
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func stop() {
        if isRegistered { registrar.unregister() }
        isRegistered = false
        lastError = nil
        activeShortcut = nil
        onTrigger = nil
    }
}
