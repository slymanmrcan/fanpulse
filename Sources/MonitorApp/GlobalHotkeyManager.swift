import Carbon.HIToolbox
import Foundation

/// Registers a system-wide Carbon shortcut (`⌃⌥F` by default) without requiring
/// macOS Accessibility permissions or external dependencies.
@MainActor
public final class GlobalHotkeyManager {
    private static let hotkeySignature: OSType = 0x464E_504C // 'FNPL'
    private static let hotkeyIDValue: UInt32 = 1

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (@MainActor () -> Void)?

    public init() {}

    /// Enables or disables the global `⌃⌥F` shortcut.
    public func setEnabled(_ enabled: Bool, onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        if enabled {
            registerIfNeeded()
        } else {
            unregister()
        }
    }

    public func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func registerIfNeeded() {
        guard hotKeyRef == nil else { return }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let userData, let eventRef else { return noErr }
                var receivedID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &receivedID
                )
                guard paramStatus == noErr,
                      receivedID.signature == GlobalHotkeyManager.hotkeySignature,
                      receivedID.id == GlobalHotkeyManager.hotkeyIDValue else {
                    return noErr
                }

                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    manager.handleHotKeyPressed()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )

        guard installStatus == noErr else {
            unregister()
            return
        }

        let hotKeyID = EventHotKeyID(
            signature: Self.hotkeySignature,
            id: Self.hotkeyIDValue
        )

        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_F),
            UInt32(controlKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        if registerStatus != noErr {
            unregister()
        }
    }

    private func handleHotKeyPressed() {
        onTrigger?()
    }
}
