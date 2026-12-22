import Foundation

nonisolated extension SettingsCatalog {
    static let keyboardShortcutsPage = page(
        .keyboardShortcuts, group: .preferences, title: "Keyboard Shortcuts", image: "keyboard",
        help: "Review and customize SakuraCord keyboard commands.",
        keywords: ["keys", "bindings", "hotkeys", "commands", "recorder"]
    )

    static let keyboardShortcutsControls: [SettingsControlMetadata] = KeyboardShortcutAction.allCases.map { action in
        SettingsControlMetadata(
            id: action.controlID,
            destination: SettingsDestination(
                page: .keyboardShortcuts,
                section: action.group.settingsSection
            ),
            label: action.title,
            help: action.help,
            keywords: action.keywords
        )
    } + [
        control(
            .shortcutReset, page: .keyboardShortcuts,
            section: .shortcutLocalData, label: "Reset All Keyboard Shortcuts",
            help: "Restore every shortcut to SakuraCord's defaults.",
            keywords: ["defaults", "restore", "clear shortcuts"]
        ),
        control(
            .globalHotkeysEnabled, page: .keyboardShortcuts,
            section: .shortcutLocalData, label: "Enable Global Hotkeys",
            help: "Allow keyboard shortcuts to work even when SakuraCord is not the focused app. Requires Accessibility permissions.",
            keywords: ["system-wide", "background", "accessibility", "hotkeys"]
        ),
    ]
}
