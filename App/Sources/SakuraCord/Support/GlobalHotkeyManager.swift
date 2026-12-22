import AppKit
import Carbon
import Foundation
import Observation
import SakuraCordModels
import SwiftUI

@MainActor
@Observable
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    private var hotkeys: [KeyboardShortcutAction: HotkeyRegistration] = [:]
    private var eventHandler: EventHandlerRef?
    private let shortcuts = KeyboardShortcutSettingsStore.shared
    private var model: AppModel?
    private var isEnabled = false
    private var notificationObserver: NSObjectProtocol?

    private init() {}

    func configure(with model: AppModel) {
        self.model = model
        registerAllHotkeys()
        startEventMonitoring()
        notificationObserver = NotificationCenter.default.addObserver(
            forName: .sakuracordKeyboardShortcutsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reloadHotkeys()
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            registerAllHotkeys()
            startEventMonitoring()
        } else {
            unregisterAllHotkeys()
            stopEventMonitoring()
        }
    }

    func reloadHotkeys() {
        guard isEnabled else { return }
        unregisterAllHotkeys()
        registerAllHotkeys()
    }

    private func registerAllHotkeys() {
        guard let model else { return }
        for action in KeyboardShortcutAction.allCases {
            guard let shortcut = shortcuts.shortcut(for: action),
                  model.keyboardShortcutActionIsEnabled(action) else { continue }
            registerHotkey(action, shortcut: shortcut)
        }
    }

    private func registerHotkey(_ action: KeyboardShortcutAction, shortcut: KeyboardShortcutChord) {
        let keyCode = keyCodeForCharacter(shortcut.key)
        guard let keyCode else { return }

        var modifiers: UInt32 = 0
        if shortcut.modifiers.contains(.command) { modifiers |= UInt32(cmdKey) }
        if shortcut.modifiers.contains(.option) { modifiers |= UInt32(optionKey) }
        if shortcut.modifiers.contains(.control) { modifiers |= UInt32(controlKey) }
        if shortcut.modifiers.contains(.shift) { modifiers |= UInt32(shiftKey) }

        guard let actionIndex = KeyboardShortcutAction.allCases.firstIndex(of: action) else { return }
        let hotKeyID = EventHotKeyID(signature: 0x5343484B, id: UInt32(actionIndex))
        var registration = HotkeyRegistration(action: action, hotKeyID: hotKeyID)

        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &registration.eventHotKeyRef)
        if status == noErr {
            hotkeys[action] = registration
        }
    }

    private func unregisterAllHotkeys() {
        for (_, registration) in hotkeys {
            if let ref = registration.eventHotKeyRef {
                UnregisterEventHotKey(ref)
            }
        }
        hotkeys.removeAll()
    }

    private func startEventMonitoring() {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                _ = manager.handleHotkeyEvent(event)
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
    }

    private func stopEventMonitoring() {
        if let handler = eventHandler {
            RemoveEventHandler(handler)
            eventHandler = nil
        }
    }

    private func handleHotkeyEvent(_ event: EventRef) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
        guard status == noErr else { return status }

        for (action, registration) in hotkeys where registration.hotKeyID.id == hotKeyID.id {
            Task { @MainActor in
                self.triggerHotkey(action)
            }
            return noErr
        }
        return OSStatus(eventNotHandledErr)
    }

    private func triggerHotkey(_ action: KeyboardShortcutAction) {
        guard isEnabled, let model else { return }
        guard model.keyboardShortcutActionIsEnabled(action) else { return }
        model.performKeyboardShortcutAction(action)
    }

    private func keyCodeForCharacter(_ character: String) -> UInt32? {
        let keyMap: [String: UInt32] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
            "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
            "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
            "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "[": 0x21, "p": 0x22,
            "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C,
            "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32, " ": 0x31, "\t": 0x30, "\r": 0x24, "\u{1b}": 0x35,
            "\u{f700}": 0x7B, "\u{f701}": 0x7C, "\u{f702}": 0x7D, "\u{f703}": 0x7E,
            "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
            "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
            "f13": 0x69, "f14": 0x6B, "f15": 0x71, "f16": 0x6C
        ]
        return keyMap[character.lowercased()]
    }

    isolated deinit {
        if let observer = notificationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        unregisterAllHotkeys()
        stopEventMonitoring()
    }
}

private struct HotkeyRegistration {
    let action: KeyboardShortcutAction
    let hotKeyID: EventHotKeyID
    var eventHotKeyRef: EventHotKeyRef?
}
